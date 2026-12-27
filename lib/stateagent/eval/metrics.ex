defmodule Stateagent.Eval.Metrics do
  @moduledoc """
  Pure metric extraction from a session's event log (evaluation probe).

  Every function here folds `Stateagent.Events.Event` lists — the same
  spine the agent loop emits to — and never talks to the network. Live
  sessions are measured by `Stateagent.Eval.Harness`; seeded sessions
  (Req.Test-stubbed) drive the unit tests.
  """

  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions
  alias Stateagent.Runner.Native.ContextState

  defmodule TurnMetric do
    @moduledoc false
    defstruct [
      :turn,
      :input_tokens,
      :output_tokens,
      :rounds,
      :latency_ms,
      :wire_message_count,
      :wire_est_tokens,
      :tool_pairs_intact
    ]
  end

  defmodule IntegrationMetric do
    @moduledoc false
    defstruct [:turn, :status, :latency_ms, :input_tokens, :output_tokens, :projection_version]
  end

  defmodule SessionMetric do
    @moduledoc false
    defstruct [
      :session_id,
      :context_strategy,
      :state,
      :turns,
      :integrations,
      :input_tokens,
      :output_tokens,
      :integrator_input_tokens,
      :integrator_output_tokens,
      :duration_ms,
      :event_count,
      :final_projection_version,
      :traceability,
      :replay_consistency,
      :tool_set_stable
    ]
  end

  @doc """
  Extracts the full metric bundle for one session from its events.
  `opts[:context_recent_turns]` (default 2) feeds the replay-consistency
  simulation.
  """
  def session_metrics(session_id, events, opts \\ []) do
    recent_limit = Keyword.get(opts, :context_recent_turns, 2)
    stats = Sessions.stats(events)

    %SessionMetric{
      session_id: session_id,
      context_strategy: strategy(events),
      state: Sessions.state(events),
      turns: turn_metrics(events),
      integrations: integration_metrics(events),
      input_tokens: stats.input_tokens,
      output_tokens: stats.output_tokens,
      integrator_input_tokens: integrator_tokens(events).input,
      integrator_output_tokens: integrator_tokens(events).output,
      duration_ms: stats.duration_ms,
      event_count: stats.event_count,
      final_projection_version: final_projection_version(events),
      traceability: traceability(events),
      replay_consistency: replay_consistency(events, recent_limit),
      tool_set_stable: tool_set_stable?(events)
    }
  end

  @doc "Per-turn token/latency/wire-shape metrics from turn events."
  def turn_metrics(events) do
    events
    |> Enum.filter(&(&1.type == "turn.started"))
    |> Enum.map(&turn_metric(events, &1))
  end

  defp turn_metric(events, started) do
    turn = started.payload["turn"]
    completed = completed_turn(events, turn)
    usage = turn_usage(completed)
    wire_messages = turn_wire_messages(events, turn)

    %TurnMetric{
      turn: turn,
      input_tokens: usage["input_tokens"] || 0,
      output_tokens: usage["output_tokens"] || 0,
      rounds: usage["rounds"] || 0,
      latency_ms: completed && DateTime.diff(completed.at, started.at, :millisecond),
      wire_message_count: wire_messages && length(wire_messages),
      wire_est_tokens: wire_messages && est_tokens(wire_messages),
      tool_pairs_intact: wire_messages && tool_pairs_intact?(wire_messages)
    }
  end

  defp turn_usage(nil), do: %{}
  defp turn_usage(completed), do: completed.payload["usage"] || %{}

  defp turn_wire_messages(events, turn) do
    case Enum.find(events, &(&1.type == "llm.request" and &1.payload["turn"] == turn)) do
      nil -> nil
      request -> request.payload |> get_in(["raw", "messages"]) |> List.wrap()
    end
  end

  defp completed_turn(events, turn) do
    Enum.find(events, &(&1.type == "turn.completed" and &1.payload["turn"] == turn))
  end

  @doc "Per-turn context-integration lifecycle metrics (summary sessions only)."
  def integration_metrics(events) do
    events
    |> Enum.filter(&(&1.type == "context.integration.started"))
    |> Enum.map(&integration_metric(events, &1))
  end

  defp integration_metric(events, started) do
    turn = started.payload["turn"]

    terminal = integration_terminal(events, turn)

    usage =
      events
      |> Enum.find(&(&1.type == "context.integration.response" and &1.payload["turn"] == turn))
      |> integration_usage()

    %IntegrationMetric{
      turn: turn,
      status: terminal && terminal.type,
      latency_ms: terminal && DateTime.diff(terminal.at, started.at, :millisecond),
      input_tokens: usage["prompt_tokens"] || 0,
      output_tokens: usage["completion_tokens"] || 0,
      projection_version: terminal && get_in(terminal.payload, ["projection", "version"])
    }
  end

  defp integration_terminal(events, turn) do
    Enum.find(
      events,
      &(&1.type in ["context.integration.completed", "context.integration.failed"] and
          &1.payload["turn"] == turn)
    )
  end

  defp integration_usage(nil), do: %{}

  defp integration_usage(response), do: get_in(response.payload, ["raw", "usage"]) || %{}

  @doc """
  Integrator token usage from `context.integration.response` raws. These
  are real cost but deliberately excluded from agent-turn totals
  (`Sessions.stats/1` only counts `llm.response`); reported separately.
  """
  def integrator_tokens(events) do
    events
    |> Enum.filter(&(&1.type == "context.integration.response"))
    |> Enum.reduce(%{input: 0, output: 0}, fn event, acc ->
      usage = get_in(event.payload, ["raw", "usage"]) || %{}

      %{
        acc
        | input: acc.input + (usage["prompt_tokens"] || 0),
          output: acc.output + (usage["completion_tokens"] || 0)
      }
    end)
  end

  @doc """
  Traceability of the final projection: every sourced entry must carry
  `source_event_ids` that resolve to events in the log. Returns
  `%{entries: n, sourced_entries: n, unresolved_ids: [...], ok: boolean}`.
  """
  def traceability(events) do
    all_ids = MapSet.new(events, & &1.event_id)

    case last_completed_projection(events) do
      nil ->
        %{entries: 0, sourced_entries: 0, unresolved_ids: [], ok: false, reason: :no_projection}

      projection ->
        sourced =
          projection
          |> sourced_entries()
          |> List.flatten()

        unresolved =
          sourced
          |> Enum.flat_map(&Map.get(&1, "source_event_ids", []))
          |> Enum.reject(&MapSet.member?(all_ids, &1))
          |> Enum.uniq()

        %{
          entries: count_entries(projection),
          sourced_entries: length(sourced),
          unresolved_ids: unresolved,
          ok: unresolved == [] and sourced != []
        }
    end
  end

  @doc """
  Replay consistency: for each turn boundary t in 2..N, restore the
  summary context state from the log truncated at turn t-1's terminal
  integration event, assemble the next-turn input with turn t's actual
  user message, and compare against turn t's live wire input. Returns
  `%{boundaries: n, matched: n, all_match: boolean, divergences: [...]}`.
  """
  def replay_consistency(events, recent_turn_limit \\ 2) do
    summary? = strategy(events) == :summary_working_memory

    if summary? do
      turns =
        events
        |> Enum.filter(&(&1.type == "turn.completed"))
        |> Enum.map(& &1.payload["turn"])
        |> Enum.uniq()
        |> Enum.sort()

      results =
        for t <- turns, t > 1 do
          boundary = boundary_event_id(events, t - 1)
          prefix = Enum.take_while(events, &(&1.id <= boundary))

          case {restored_assembly(prefix, recent_turn_limit, events, t),
                live_wire_input(events, t)} do
            {{:ok, restored}, {:ok, live}} ->
              {t, restored == live, divergence(restored, live)}

            {error, _} ->
              {t, false, {:restore_error, error}}
          end
        end

      %{
        boundaries: length(results),
        matched: Enum.count(results, &elem(&1, 1)),
        all_match: results != [] and Enum.all?(results, &elem(&1, 1)),
        divergences:
          results
          |> Enum.reject(&elem(&1, 1))
          |> Enum.map(&%{turn: elem(&1, 0), detail: elem(&1, 2)})
      }
    else
      %{boundaries: 0, matched: 0, all_match: false, divergences: [], reason: :not_summary}
    end
  end

  ## Internals

  # Probe finding detector: the tool list advertised on the wire must not
  # change within an evaluation session (a cold VM
  # must not offer fewer tools on its first turn than on later ones).
  defp tool_set_stable?(events) do
    tool_sets =
      events
      |> Enum.filter(&(&1.type == "llm.request"))
      |> Enum.map(&(get_in(&1.payload, ["raw", "tools"]) |> tool_names()))
      |> Enum.uniq()

    length(tool_sets) <= 1
  end

  defp tool_names(tools) when is_list(tools) do
    Enum.map(tools, & &1["function"]["name"])
  end

  defp tool_names(_other), do: []

  defp strategy(events), do: Stateagent.Agent.ContextStrategy.load(events)

  defp boundary_event_id(events, prev_turn) do
    terminal =
      Enum.find(
        events,
        &(&1.type in ["context.integration.completed", "context.integration.failed"] and
            &1.payload["turn"] == prev_turn and
            Map.get(&1.payload, "trigger", "turn_end") == "turn_end")
      )

    (terminal ||
       Enum.find(events, &(&1.type == "turn.completed" and &1.payload["turn"] == prev_turn))).id
  end

  defp restored_assembly(prefix_events, recent_turn_limit, all_events, turn) do
    with {:ok, user_message} <- turn_user_message(all_events, turn) do
      state = ContextState.restore(prefix_events, recent_turn_limit)
      {messages, _prefix_len} = ContextState.assemble(state, user_message)
      {:ok, messages}
    end
  end

  defp turn_user_message(events, turn) do
    case Enum.find(events, &(&1.type == "message.user" and &1.payload["turn"] == turn)) do
      nil -> {:error, :user_message_not_found}
      event -> {:ok, event.payload["text"]}
    end
  end

  defp live_wire_input(events, turn) do
    case Enum.find(events, &(&1.type == "llm.request" and &1.payload["turn"] == turn)) do
      nil -> {:error, :request_not_found}
      request -> {:ok, get_in(request.payload, ["raw", "messages"])}
    end
  end

  defp divergence(restored, live) do
    restored_list = List.wrap(restored)
    live_list = List.wrap(live)

    if length(restored_list) != length(live_list) do
      %{kind: :length, restored: length(restored_list), live: length(live_list)}
    else
      index =
        Enum.find_index(Enum.zip(restored_list, live_list), fn {a, b} -> a != b end)

      %{kind: :message, index: index}
    end
  end

  defp tool_pairs_intact?(messages) when is_list(messages) do
    tool_call_ids =
      messages
      |> Enum.flat_map(fn m ->
        case m do
          %{"role" => "assistant", "tool_calls" => calls} when is_list(calls) ->
            Enum.map(calls, & &1["id"])

          _other ->
            []
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    answered =
      messages
      |> Enum.filter(&(&1["role"] == "tool" and is_binary(&1["tool_call_id"])))
      |> MapSet.new(& &1["tool_call_id"])

    MapSet.subset?(tool_call_ids, answered)
  end

  defp est_tokens(messages) do
    size = Jason.encode!(messages) |> byte_size()
    div(size + 3, 4)
  end

  defp last_completed_projection(events) do
    events
    |> Enum.reverse()
    |> Enum.find_value(nil, fn
      %Event{type: "context.integration.completed", payload: %{"projection" => p}} -> p
      _other -> nil
    end)
  end

  @sourced_keys ["active_decisions", "superseded_decisions", "known_facts", "outcome_artifacts"]

  defp sourced_entries(projection) do
    Enum.flat_map(@sourced_keys, fn key ->
      projection |> Map.get(key, []) |> List.wrap()
    end) ++
      (projection
       |> Map.get("delegated_work", %{})
       |> Enum.flat_map(fn {_status, items} -> List.wrap(items) end)) ++
      (projection
       |> Map.get("sections", [])
       |> List.wrap()
       |> Enum.flat_map(&List.wrap(&1["entries"])))
  end

  defp count_entries(projection) do
    scalar_keys = [
      "conversational_summary",
      "objective",
      "success_criteria",
      "constraints",
      "open_questions",
      "next_actions"
    ]

    scalar_count =
      scalar_keys
      |> Enum.map(&projection[&1])
      |> Enum.map(fn
        nil -> 0
        "" -> 0
        list when is_list(list) -> length(list)
        _string -> 1
      end)
      |> Enum.sum()

    scalar_count + length(sourced_entries(projection))
  end

  defp final_projection_version(events) do
    case last_completed_projection(events) do
      nil -> 0
      projection -> projection["version"] || 0
    end
  end
end
