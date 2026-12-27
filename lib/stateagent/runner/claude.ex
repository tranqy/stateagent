defmodule Stateagent.Runner.Claude do
  @moduledoc """
  External runner adapter for Claude Code's documented stream-json CLI.

  Claude owns its configured tool permission policy. Stateagent captures every
  output line verbatim and normalizes only documented assistant, tool, and
  result messages; centralized external-tool approval is deferred to the MCP
  integration.
  """

  @behaviour Stateagent.Runner

  alias Stateagent.Events
  alias Stateagent.Redaction
  alias Stateagent.Runner.Claude.Discovery
  alias Stateagent.Runner.Claude.Provider
  alias Stateagent.Runner.NDJSON

  @impl true
  def capabilities(opts), do: Discovery.capabilities(opts)

  @impl true
  def first_turn(prompt, opts) do
    case Provider.bind_selections(opts) do
      {:ok, opts} -> execute(Provider.command(prompt, opts), nil, opts)
      {:error, reason} -> selection_error(reason, opts)
    end
  end

  @impl true
  def continue_turn(handle, user_message, opts) do
    case Provider.bind_selections(opts) do
      {:ok, opts} -> execute(Provider.continue_command(handle, user_message, opts), handle, opts)
      {:error, reason} -> selection_error(reason, opts)
    end
  end

  @impl true
  def recoverable?(:max_turns_exceeded), do: true
  def recoverable?(_reason), do: false

  defp execute(spec, handle, opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    turn = Keyword.get(opts, :turn, 1)
    command = Keyword.get(opts, :command_runner, Stateagent.Runner.PortCommand)

    {:ok, started} = emit(session_id, "turn.started", %{"turn" => turn}, opts)

    {:ok, request} =
      emit(session_id, "llm.request", request_payload(spec, turn), opts, started.event_id)

    initial = %{
      provider_state: Provider.initial_state(handle),
      invalid_lines: 0,
      causation_id: request.event_id
    }

    # The port's durable os.spawned record chains to the request that spawned it.
    spec = Map.put(spec, :causation_id, request.event_id)

    Process.put(process_key(), initial)

    command_result =
      command.run(spec, fn raw ->
        state = Process.get(process_key())
        Process.put(process_key(), consume_line(raw, state, opts))
      end)

    state = Process.delete(process_key()) || initial
    finish(command_result, state, opts)
  rescue
    error -> emit_error_and_return({:adapter_error, Exception.message(error)}, opts)
  after
    Process.delete(process_key())
  end

  defp consume_line(raw, state, opts) do
    session_id = Keyword.fetch!(opts, :session_id)

    {:ok, raw_event} =
      emit(
        session_id,
        "runner.raw",
        %{"runner" => "claude", "stream" => "combined", "raw" => raw},
        opts,
        state.causation_id
      )

    case NDJSON.decode_line(raw) do
      {:json, message, _raw} ->
        {provider_state, normalized} = Provider.consume(message, state.provider_state)

        normalized
        |> Enum.map(fn {type, payload} ->
          {type, Map.put_new(payload, "turn", Keyword.get(opts, :turn, 1))}
        end)
        |> emit_normalized(raw_event.event_id, %{state | provider_state: provider_state}, opts)

      {:blank, _raw} ->
        %{state | causation_id: raw_event.event_id}

      {:invalid, _error, _raw} ->
        %{state | invalid_lines: state.invalid_lines + 1, causation_id: raw_event.event_id}
    end
  end

  defp emit_normalized(events, cause, state, opts) do
    Enum.reduce(events, %{state | causation_id: cause}, fn {type, payload}, acc ->
      {:ok, event} =
        emit(Keyword.fetch!(opts, :session_id), type, payload, opts, acc.causation_id)

      %{acc | causation_id: event.event_id}
    end)
  end

  defp finish({:error, reason}, state, opts), do: fail({:command_error, reason}, state, opts)

  defp finish({:ok, status}, state, opts) do
    finish_outcome(Provider.outcome(status, state.provider_state), state, opts)
  end

  defp finish_outcome({:ok, handle, final_text, stop_reason}, state, opts) do
    turn = Keyword.get(opts, :turn, 1)

    {:ok, _completed} =
      emit(
        Keyword.fetch!(opts, :session_id),
        "turn.completed",
        %{"turn" => turn, "final_text" => final_text, "stop_reason" => stop_reason},
        opts,
        state.causation_id
      )

    {:ok,
     %{
       session_id: Keyword.fetch!(opts, :session_id),
       runner_state: handle,
       final_text: final_text,
       stop_reason: stop_reason,
       turn: turn
     }}
  end

  defp finish_outcome({:error, {:missing_result, status}, nil}, state, opts) do
    fail({:missing_result, status, state.invalid_lines}, state, opts)
  end

  defp finish_outcome({:error, reason, handle}, state, opts) do
    {:ok, error} = emit_error(reason, state.causation_id, opts)

    if recoverable?(reason) do
      turn = Keyword.get(opts, :turn, 1)

      {:ok, _completed} =
        emit(
          Keyword.fetch!(opts, :session_id),
          "turn.completed",
          %{"turn" => turn, "final_text" => "", "stop_reason" => to_string(reason)},
          opts,
          error.event_id
        )

      {:error, reason, handle}
    else
      {:error, reason, handle}
    end
  end

  defp fail(reason, state, opts) do
    {:ok, _event} = emit_error(reason, state.causation_id, opts)
    {:error, reason}
  end

  defp emit_error_and_return(reason, opts) do
    {:ok, _event} = emit_error(reason, Keyword.get(opts, :causation_id), opts)
    {:error, reason}
  end

  defp selection_error(reason, opts) do
    {:ok, _event} = emit_error(:selection_policy_rejected, Keyword.get(opts, :causation_id), opts)
    {:error, reason}
  end

  defp emit_error(reason, cause, opts) do
    emit(
      Keyword.fetch!(opts, :session_id),
      "error",
      error_payload(reason),
      opts,
      cause
    )
  end

  defp error_payload({:claude_error, details}) when is_map(details) do
    %{
      "stage" => "claude",
      "reason" => %{
        "kind" => "claude_error",
        "code" => details.code,
        "status" => details.status,
        "message" => details.message
      }
    }
  end

  defp error_payload(reason), do: %{"stage" => "claude", "reason" => inspect(reason)}

  defp request_payload(spec, turn) do
    %{
      "turn" => turn,
      "raw" => %{"executable" => spec.executable, "args" => spec.args}
    }
  end

  defp emit(session_id, type, payload, opts, cause \\ nil) do
    actor_type = if type in ["llm.response", "tool.call"], do: :agent, else: :runner

    actor_id =
      if actor_type == :agent, do: "claude", else: Keyword.get(opts, :runner_id, "claude")

    Events.emit(session_id, type, Redaction.event_payload(type, payload),
      causation_id: cause || Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      provenance:
        Events.provenance(actor_type, actor_id,
          initiated_by: Events.actor(:user, "operator"),
          runner: Events.actor(:runner, "claude")
        )
    )
  end

  defp process_key, do: {__MODULE__, :state}
end
