defmodule Stateagent.Runner.Native do
  @moduledoc """
  Native Stateagent runner backed by `Stateagent.Agent.Loop`.

  This adapter keeps the OpenAI-compatible loop behind the runner contract so
  the session harness does not depend on its implementation or wire dialect.
  """

  @behaviour Stateagent.Runner

  alias Stateagent.Agent.ContextCompiler
  alias Stateagent.Agent.ContextProjection
  alias Stateagent.Agent.Loop
  alias Stateagent.Delegation.CapabilitySnapshot
  alias Stateagent.Events
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.Native.ContextContinuation
  alias Stateagent.Runner.Native.ContextState
  alias Stateagent.Runner.Native.Discovery
  alias Stateagent.Runner.Native.MidTurnIntegration
  alias Stateagent.Runner.SelectionBinding

  @impl true
  def capabilities(opts), do: Discovery.capabilities(opts)

  @impl true
  def delegation_capabilities(opts) do
    snapshot_opts =
      [capability_loader: Keyword.get(opts, :capability_loader, Catalog)]
      |> Keyword.put(:capability_opts, Keyword.get(opts, :delegation_capability_opts, []))

    CapabilitySnapshot.resolve(snapshot_opts)
  end

  @impl true
  def first_turn(prompt, opts) do
    case bind_selections(opts) do
      {:ok, opts} ->
        case context_strategy(opts) do
          :full_conversation ->
            prompt |> Loop.run(harness_opts(opts)) |> wrap_state()

          :summary_working_memory ->
            loop_opts =
              opts |> harness_opts() |> MidTurnIntegration.put_hook(ContextProjection.empty())

            prompt |> Loop.run(loop_opts) |> finalize_first_turn(opts)
        end

      {:error, reason} ->
        selection_error(reason, opts)
    end
  end

  @impl true
  def continue_turn(messages, user_message, opts) do
    case bind_selections(opts) do
      {:ok, opts} ->
        case {context_strategy(opts), messages} do
          {:full_conversation, messages} when is_list(messages) ->
            next_state = messages ++ [%{"role" => "user", "content" => user_message}]

            case Loop.run_turn(next_state, harness_opts(opts)) do
              {:error, reason} -> {:error, reason, next_state}
              result -> wrap_state(result)
            end

          {:summary_working_memory, %ContextState{} = state} ->
            {next_state, prefix_length} = ContextState.assemble(state, user_message)

            next_state
            |> Loop.run_turn(
              opts
              |> harness_opts()
              |> MidTurnIntegration.put_hook(state.projection)
            )
            |> finalize_summary_turn(state, prefix_length, false, opts)

          {:summary_working_memory, _other} ->
            {:error, :invalid_summary_context_state}
        end

      {:error, reason} ->
        selection_error(reason, opts)
    end
  end

  @impl true
  def extend_turn(continuation, additional_rounds, opts) do
    case bind_selections(opts) do
      {:ok, opts} ->
        case continuation do
          %ContextContinuation{} = context ->
            # The paused loop carries the hook's accumulator; the projection
            # here only seeds a continuation that predates it.
            projection =
              if context.state, do: context.state.projection, else: ContextProjection.empty()

            context.loop
            |> Loop.extend_turn(
              additional_rounds,
              opts |> harness_opts() |> MidTurnIntegration.put_hook(projection)
            )
            |> finalize_summary_turn(
              context.state,
              context.prefix_length,
              context.first_turn,
              opts
            )

          continuation ->
            continuation
            |> Loop.extend_turn(additional_rounds, harness_opts(opts))
            |> wrap_state()
        end

      {:error, reason} ->
        selection_error(reason, opts)
    end
  end

  @impl true
  def recoverable?(:max_turns_exceeded), do: true
  def recoverable?(_reason), do: false

  @doc false
  def restore_state(messages, events, opts) do
    case context_strategy(opts) do
      :full_conversation -> messages
      :summary_working_memory -> ContextState.restore(events, recent_turn_limit(opts))
    end
  end

  defp bind_selections(opts) do
    if Keyword.get(opts, :runner_id, "native") == "native" do
      SelectionBinding.bind(opts, "native", %{
        validate_model: &validate_model/1,
        validate_permission: &validate_permission/1,
        reject_conflicts: fn opts, model, _permission ->
          with :ok <- SelectionBinding.reject_conflict(opts, "native", :model, model),
               :ok <- validate_permission_gate(opts) do
            :ok
          end
        end,
        reject_raw_arguments: fn _opts -> :ok end,
        finish: fn opts, model, _permission, _derived ->
          {:ok, Keyword.put(opts, :model, model)}
        end
      })
    else
      # A custom runner may delegate its loop mechanics to Native while owning
      # a different provider policy. Its adapter, not Native, owns that mapping.
      {:ok, opts}
    end
  end

  defp validate_model(model) when is_binary(model) and model != "", do: :ok

  defp validate_model(model),
    do: {:error, {:invalid_selection_provider_value, "native", :model, model}}

  defp validate_permission(:operator_approval), do: :ok

  defp validate_permission(permission),
    do: {:error, {:invalid_selection_provider_value, "native", :permission_mode, permission}}

  defp validate_permission_gate(opts) do
    if is_function(Keyword.get(opts, :on_permission), 1),
      do: :ok,
      else: {:error, {:selection_permission_enforcement_missing, "native", :operator_approval}}
  end

  defp selection_error(reason, opts) do
    Events.emit(
      Keyword.fetch!(opts, :session_id),
      "error",
      %{
        "stage" => "native.selection",
        "turn" => Keyword.get(opts, :turn, 1),
        "reason" => "selection_policy_rejected"
      },
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      provenance:
        Events.provenance(:runner, Keyword.get(opts, :runner_id, "native"),
          initiated_by: Events.actor(:user, "operator"),
          runner: Events.actor(:runner, "native")
        )
    )

    {:error, reason}
  end

  defp harness_opts(opts) do
    workspace = Keyword.fetch!(opts, :workspace)

    opts
    |> Keyword.put(:workspace, workspace)
    |> Keyword.put(:emit_session_started, false)
    |> Keyword.put(:emit_permission_decision, false)
    # The checkpoint tool is offered only where a call integrates context.
    |> MidTurnIntegration.offer_checkpoint_tool(context_strategy(opts) == :summary_working_memory)
  end

  defp wrap_state({:ok, result}) do
    {:ok, result |> Map.put(:runner_state, result.messages) |> Map.delete(:messages)}
  end

  defp wrap_state(error), do: error

  defp finalize_first_turn({:ok, _result} = ok, opts),
    do: finalize_summary_turn(ok, nil, 0, true, opts)

  # A first turn paused by the round budget keeps the summary continuation,
  # so extending it still finalizes into a `ContextState`.
  defp finalize_first_turn({:error, _reason, _loop} = paused, opts),
    do: finalize_summary_turn(paused, nil, 0, true, opts)

  # API/transport failures (`{:error, reason}`) have no continuation.
  defp finalize_first_turn(error, _opts), do: error

  defp finalize_summary_turn({:ok, result}, state, prefix_length, first_turn, opts) do
    {acc, result} = Map.pop(result, :round_boundary_acc)

    {messages, prefix_length, mid_turn_projection} =
      MidTurnIntegration.finalize(acc, result.messages, prefix_length, first_turn)

    state =
      if first_turn,
        do: ContextState.from_first_turn(messages, recent_turn_limit(opts)),
        else: ContextState.advance(state, messages, prefix_length, recent_turn_limit(opts))

    # A mid-turn integration already advanced the projection and its cursor;
    # the turn-end integration builds on it.
    state =
      if mid_turn_projection,
        do: ContextState.put_projection(state, mid_turn_projection),
        else: state

    finish_summary_result(result, state, opts)
  end

  defp finalize_summary_turn({:error, reason, loop}, state, prefix_length, first_turn, _opts) do
    continuation = %ContextContinuation{
      loop: loop,
      state: state,
      prefix_length: prefix_length,
      first_turn: first_turn
    }

    {:error, reason, continuation}
  end

  defp finalize_summary_turn(error, _state, _prefix_length, _first_turn, _opts), do: error

  defp finish_summary_result(result, state, opts) do
    state =
      case ContextCompiler.integrate(result.session_id, state.projection, result.turn, opts) do
        {:ok, projection, _event_id} -> ContextState.put_projection(state, projection)
        {:error, _reason} -> state
      end

    {:ok, result |> Map.put(:runner_state, state) |> Map.delete(:messages)}
  end

  defp context_strategy(opts), do: Keyword.get(opts, :context_strategy, :full_conversation)
  defp recent_turn_limit(opts), do: Keyword.get(opts, :context_recent_turns, 2)
end
