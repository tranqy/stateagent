defmodule Stateagent.Runner.Codex do
  @moduledoc """
  Stable Stateagent runner for the volatile `codex exec --json` protocol.

  Codex owns permissions, tools, and conversation history. Stateagent stores
  only the opaque thread handle and observes the provider through raw and
  conservatively normalized events.
  """

  @behaviour Stateagent.Runner

  alias Stateagent.Events
  alias Stateagent.Redaction
  alias Stateagent.Runner.Codex.Discovery
  alias Stateagent.Runner.Codex.Provider
  alias Stateagent.Runner.NDJSON
  alias Stateagent.Runner.PortCommand

  @impl true
  def capabilities(opts), do: Discovery.capabilities(opts)

  @impl true
  def first_turn(prompt, opts), do: run_turn(nil, prompt, opts)

  @impl true
  def continue_turn(%{thread_id: thread_id}, prompt, opts) when is_binary(thread_id) do
    run_turn(thread_id, prompt, opts)
  end

  def continue_turn(state, _prompt, _opts), do: {:error, {:invalid_runner_state, state}}

  @impl true
  def recoverable?(_reason), do: false

  defp run_turn(thread_id, prompt, opts) do
    provider = Keyword.get(opts, :codex_provider, Provider)

    case Provider.bind_selections(opts) do
      {:ok, opts} ->
        context = context(opts)
        {:ok, started} = emit(context, "turn.started", %{"turn" => context.turn})
        context = %{context | causation_id: started.event_id}
        accumulator_key = {__MODULE__, make_ref()}

        Process.put(accumulator_key, %{
          provider_state: provider.initial_state(thread_id),
          invalid_lines: 0,
          context: context
        })

        command = Keyword.get(opts, :command_runner, PortCommand)

        spec =
          if thread_id do
            provider.continue_command(thread_id, prompt, opts)
          else
            provider.command(prompt, opts)
          end

        # The port's durable os.spawned record chains to the turn that spawned it.
        spec = Map.put(spec, :causation_id, context.causation_id)

        result =
          command.run(spec, fn raw ->
            state = Process.get(accumulator_key)
            context = state.context

            {:ok, raw_event} =
              emit(context, "runner.raw", %{
                "runner" => "codex",
                "stream" => "stdout",
                "raw" => raw
              })

            context = %{context | causation_id: raw_event.event_id}
            state = %{state | context: context}
            Process.put(accumulator_key, consume(raw, provider, state))
          end)

        state = Process.delete(accumulator_key)
        finish(result, provider.outcome(result_status(result), state.provider_state), state)

      {:error, reason} ->
        context = context(opts)

        {:ok, _error} =
          emit(context, "error", %{
            "stage" => "codex.selection",
            "turn" => context.turn,
            "reason" => "selection_policy_rejected"
          })

        {:error, reason}
    end
  end

  defp consume(raw, provider, state) do
    case NDJSON.decode_line(raw) do
      {:json, wire, _raw} ->
        {provider_state, normalized} = provider.consume(wire, state.provider_state)

        context =
          Enum.reduce(normalized, state.context, fn {type, payload}, context ->
            {:ok, event} = emit(context, type, payload)
            %{context | causation_id: event.event_id}
          end)

        %{state | provider_state: provider_state, context: context}

      {:invalid, _error, _raw} ->
        %{state | invalid_lines: state.invalid_lines + 1}

      {:blank, _raw} ->
        state
    end
  end

  defp finish({:ok, 0}, {:ok, thread_id, final_text, stop_reason}, state) do
    context = state.context

    {:ok, _completed} =
      emit(context, "turn.completed", %{
        "turn" => context.turn,
        "stop_reason" => stop_reason,
        "final_text" => final_text
      })

    {:ok,
     %{
       session_id: context.session_id,
       runner_state: %{thread_id: thread_id},
       final_text: final_text,
       stop_reason: stop_reason,
       turn: context.turn
     }}
  end

  defp finish({:error, reason}, _outcome, state) do
    fail({:command_error, reason}, nil, state.context)
  end

  defp finish(_result, {:error, reason, thread_id}, state) do
    fail(reason, thread_id, state.context)
  end

  defp result_status({:ok, status}), do: status
  defp result_status({:error, _reason}), do: 1

  defp fail(reason, thread_id, context) do
    {:ok, _error} =
      emit(context, "error", %{
        "stage" => "codex.exec",
        "turn" => context.turn,
        "reason" => inspect(reason)
      })

    if thread_id do
      {:error, reason, %{thread_id: thread_id}}
    else
      {:error, reason}
    end
  end

  defp emit(context, type, payload) do
    Events.emit(context.session_id, type, Redaction.event_payload(type, payload),
      causation_id: context.causation_id,
      correlation_id: context.correlation_id,
      provenance:
        Events.provenance(:runner, context.runner_id,
          initiated_by: Events.actor(:user, "operator"),
          executor: Events.actor(:os, "codex"),
          runner: Events.actor(:runner, context.runner_id)
        )
    )
  end

  defp context(opts) do
    %{
      session_id: Keyword.fetch!(opts, :session_id),
      turn: Keyword.get(opts, :turn, 1),
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      runner_id: Keyword.get(opts, :runner_id, "codex")
    }
  end
end
