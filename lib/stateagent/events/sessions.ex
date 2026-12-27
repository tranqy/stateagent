defmodule Stateagent.Events.Sessions do
  @moduledoc """
  Read-only session summaries and statistics derived from the event log.

  Everything here is a query over — or a pure fold of — the append-only
  `events` table. This module exists for subscribers (the Observatory
  LiveViews in particular) and adds **no write paths**: sessions are not
  rows anywhere, they are just distinct `session_id`s in the event log.

  A session's state is derived, never stored:

    * `:ended` — the session emitted a `session.ended` event (close,
      cancel, idle timeout, unusable first turn) and was not resumed since
    * `:error` — no `session.ended`, and an `error` ended the latest turn.
      It lasts until the next turn boundary or a resume. An `error` with
      stage `tool.call` is not one of these: the model gets it as a tool
      result and the turn goes on
    * `:paused` — the latest turn boundary is `turn.paused`: its round budget
      was consumed, but the live runner retains a continuation that can be
      extended without adding a user message
    * `:idle` — the latest turn boundary is a `turn.completed` that requires
      no context integration, or the context integration it opened has
      completed or failed: the session is between turns awaiting the next
      message. Summary-mode completion remains `:running` from
      `turn.completed` through either terminal integration event. Only a
      `turn_end` integration counts (or one without a trigger, from an older
      log); a mid-turn integration never changes the state. NOTE: this
      is what the LOG
      says; whether a process is actually alive to receive a message is a
      Registry question (`Stateagent.Agent.alive?/1`) — the Observatory
      renders a dead-but-log-idle session as stale, not idle
    * `:running` — anything else (a turn is in flight)

  A resumed `session.started` starts over from `:idle`: only later events
  count. `llm.token` rows never affect the state — they are persisted in
  batches and can land after the event that ended their turn.

  `apply_event/2` is the incremental version of the same fold, used by live
  subscribers to update a summary from a broadcast event without re-querying
  the database.

  ## Materialized counters

  The fold is also *materialized*: every emit folds its event into a
  `session_summaries` row (transactionally with the event insert), so the
  Observatory index reads counters instead of re-running a full-table
  `json_extract` aggregation on every mount. The log stays the only source
  of truth — rows are a rebuildable cache, backfilled lazily for sessions
  that predate the table, and `rebuild_messages/1` reconstruction is
  unaffected (deltas stitch back into the exact history, see
  `reconstructed_messages/2`).
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions.Summary
  alias Stateagent.Events.Transcript
  alias Stateagent.Repo

  @type state :: :running | :paused | :idle | :ended | :error

  @states [:running, :paused, :idle, :ended, :error]

  @type summary :: %{
          session_id: String.t(),
          started_at: DateTime.t(),
          last_event_at: DateTime.t(),
          # nil only for in-memory summaries folded from live broadcasts whose
          # rows are not persisted yet (batched tokens); materialized rows
          # always carry the last persisted id.
          last_event_id: pos_integer() | nil,
          event_count: non_neg_integer(),
          state: state(),
          context_strategy: String.t() | nil,
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer()
        }

  @doc """
  Summarizes every session in the event log, most recently active first.

  Reads the materialized per-session summary rows; sessions present in the
  log but missing a row (pre-dating the table) are backfilled from the log
  once, in one transaction, and materialized on the way out.
  """
  @spec list_summaries() :: [summary()]
  def list_summaries do
    rows = Repo.all(Summary)
    known = MapSet.new(rows, & &1.session_id)
    backfilled = backfill_summaries(missing_session_ids(known))

    (Enum.map(rows, &Summary.to_summary/1) ++ backfilled)
    |> Enum.sort_by(& &1.last_event_id, :desc)
  end

  defp missing_session_ids(known) do
    query = from(e in Event, distinct: true, select: e.session_id)

    if Enum.empty?(known) do
      Repo.all(query)
    else
      known = MapSet.to_list(known)
      Repo.all(where(query, [e], e.session_id not in ^known))
    end
  end

  # One pass over the missing sessions' events; runs in a single immediate
  # transaction so the computed rows can't lose a concurrent emit's fold
  # (any later emit reads these rows as its base and folds forward).
  @spec backfill_summaries([String.t()]) :: [summary()]
  defp backfill_summaries([]), do: []

  defp backfill_summaries(session_ids) do
    {:ok, summaries} =
      Repo.transaction(fn ->
        session_ids
        |> summaries_by_session()
        |> Repo.all()
        |> Enum.map(fn row ->
          summary = finalize_summary(row)
          write_summary!(summary)
          summary
        end)
      end)

    summaries
  end

  # Inside a caller's transaction (emit/flush): loads the materialized row,
  # falling back to a one-time backfill fold for sessions that predate the
  # table. `nil` means a brand-new session with no prior events.
  @doc false
  @spec materialized_summary(String.t()) :: summary() | nil
  def materialized_summary(session_id) do
    case Repo.get(Summary, session_id) do
      %Summary{} = row ->
        Summary.to_summary(row)

      nil ->
        case Repo.one(summaries_by_session(session_id)) do
          nil -> nil
          row -> backfilled_summary(row)
        end
    end
  end

  defp backfilled_summary(row) do
    summary = finalize_summary(row)
    write_summary!(summary)
    summary
  end

  # Folds one event into the materialized row for its session. Must run in
  # the caller's transaction with `base` computed over pre-insert state (see
  # `materialized_summary/1`).
  @doc false
  @spec write_applied(summary() | nil, Event.t()) :: summary()
  def write_applied(base, %Event{} = event) do
    event |> then(&apply_event(base, &1)) |> write_summary!()
  end

  # Pre-insert summary bases for a batch of session ids (emit_batch's first
  # transactional step). Must run before the batch's inserts land.
  @doc false
  @spec bases([String.t()]) :: %{String.t() => summary() | nil}
  def bases(session_ids) do
    Map.new(Enum.uniq(session_ids), fn session_id ->
      {session_id, materialized_summary(session_id)}
    end)
  end

  # Folds a batch of events into their sessions' summaries and writes one
  # row per session. Caller supplies the pre-insert `bases` (see `bases/1`)
  # and must run this inside its transaction.
  @doc false
  @spec materialize_events!([Event.t()], %{String.t() => summary() | nil}) :: :ok
  def materialize_events!(events, bases) do
    events
    |> Enum.group_by(& &1.session_id)
    |> Enum.each(fn {session_id, events} ->
      events
      |> Enum.reduce(Map.fetch!(bases, session_id), fn event, summary ->
        apply_event(summary, event)
      end)
      |> write_summary!()
    end)

    :ok
  end

  @doc false
  @spec write_summary!(summary()) :: summary()
  def write_summary!(summary) do
    %Summary{session_id: summary.session_id}
    |> Summary.changeset(summary)
    |> Repo.insert!(
      on_conflict: {:replace_all_except, [:session_id]},
      conflict_target: :session_id
    )

    summary
  end

  @doc "The summary `state` as a stored string."
  @spec encode_state(state()) :: String.t()
  def encode_state(state) when state in @states, do: Atom.to_string(state)

  @doc "The stored `state` string as the summary `state` atom."
  @spec decode_state(String.t()) :: state()
  def decode_state("running"), do: :running
  def decode_state("paused"), do: :paused
  def decode_state("idle"), do: :idle
  def decode_state("ended"), do: :ended
  def decode_state("error"), do: :error
  def decode_state(_unknown), do: :running

  defp summaries_by_session(session_ids) when is_list(session_ids) do
    where(summaries_by_session(), [e], e.session_id in ^session_ids)
  end

  defp summaries_by_session(session_id) when is_binary(session_id) do
    where(summaries_by_session(), [e], e.session_id == ^session_id)
  end

  # The one-pass per-session aggregation the summary fold is materialized
  # from: first/last event time, event count, the derived terminal state's
  # inputs, and token usage summed out of the `llm.response` payloads.
  defp summaries_by_session do
    from e in Event,
      group_by: e.session_id,
      order_by: [desc: max(e.id)],
      select: %{
        session_id: e.session_id,
        started_at: min(e.at),
        last_event_at: max(e.at),
        event_count: count(e.id),
        last_event_id: max(e.id),
        last_ended_id: max(fragment("CASE WHEN ? = 'session.ended' THEN ? END", e.type, e.id)),
        last_resumed_id:
          max(
            fragment(
              "CASE WHEN ? = 'session.started' AND json_extract(?, '$.resumed') = 1 THEN ? END",
              e.type,
              e.payload,
              e.id
            )
          ),
        summary_context_count:
          sum(
            fragment(
              "CASE WHEN ? = 'session.started' AND json_extract(?, '$.context_strategy') = 'summary_working_memory' THEN 1 ELSE 0 END",
              e.type,
              e.payload
            )
          ),
        full_context_count:
          sum(
            fragment(
              "CASE WHEN ? = 'session.started' AND json_extract(?, '$.context_strategy') = 'full_conversation' THEN 1 ELSE 0 END",
              e.type,
              e.payload
            )
          ),
        last_error_id:
          max(
            fragment(
              "CASE WHEN ? = 'error' AND COALESCE(json_extract(?, '$.stage'), '') <> 'tool.call' THEN ? END",
              e.type,
              e.payload,
              e.id
            )
          ),
        last_turn_started_id:
          max(fragment("CASE WHEN ? = 'turn.started' THEN ? END", e.type, e.id)),
        last_turn_extended_id:
          max(fragment("CASE WHEN ? = 'turn.extended' THEN ? END", e.type, e.id)),
        last_turn_paused_id:
          max(fragment("CASE WHEN ? = 'turn.paused' THEN ? END", e.type, e.id)),
        last_turn_completed_id:
          max(fragment("CASE WHEN ? = 'turn.completed' THEN ? END", e.type, e.id)),
        last_context_integration_started_id:
          max(
            fragment(
              "CASE WHEN ? = 'context.integration.started' AND COALESCE(json_extract(?, '$.trigger'), 'turn_end') = 'turn_end' THEN ? END",
              e.type,
              e.payload,
              e.id
            )
          ),
        last_context_integration_terminal_id:
          max(
            fragment(
              "CASE WHEN ? IN ('context.integration.completed', 'context.integration.failed') AND COALESCE(json_extract(?, '$.trigger'), 'turn_end') = 'turn_end' THEN ? END",
              e.type,
              e.payload,
              e.id
            )
          ),
        input_tokens:
          sum(
            fragment(
              "CASE WHEN ? = 'llm.response' THEN COALESCE(json_extract(?, '$.raw.usage.prompt_tokens'), 0) ELSE 0 END",
              e.type,
              e.payload
            )
          ),
        output_tokens:
          sum(
            fragment(
              "CASE WHEN ? = 'llm.response' THEN COALESCE(json_extract(?, '$.raw.usage.completion_tokens'), 0) ELSE 0 END",
              e.type,
              e.payload
            )
          )
      }
  end

  @doc """
  The most recent `limit` events across all sessions, newest first.

  `:exclude_types` drops event types before the limit is applied — the
  firehose page uses it to keep its bounded buffer free of `llm.token`
  volume by default (a streaming turn emits one per delta chunk, which
  would push every interesting event out of the window).
  """
  @spec recent_events(pos_integer(), keyword()) :: [Event.t()]
  def recent_events(limit, opts \\ []) do
    exclude = Keyword.get(opts, :exclude_types, [])

    query =
      case exclude do
        [] ->
          from e in Event, order_by: [desc: e.id], limit: ^limit

        types ->
          from e in Event, where: e.type not in ^types, order_by: [desc: e.id], limit: ^limit
      end

    Repo.all(query)
  end

  @doc """
  Folds one live event into a summary (or `nil` for a session not seen
  yet), keeping it consistent with what `list_summaries/0` would compute.
  """
  @spec apply_event(summary() | nil, Event.t()) :: summary()
  def apply_event(nil, %Event{} = event) do
    apply_event(
      %{
        session_id: event.session_id,
        started_at: event.at,
        last_event_at: event.at,
        last_event_id: event.id,
        event_count: 0,
        state: :running,
        context_strategy: nil,
        input_tokens: 0,
        output_tokens: 0
      },
      event
    )
  end

  def apply_event(summary, %Event{} = event) do
    {input, output} = usage(event)
    summary = put_context_strategy(summary, event)

    %{
      summary
      | # A deferred token can be folded after a newer event.
        last_event_at: Enum.max([summary.last_event_at, event.at], DateTime),
        # Batched token broadcasts carry no persisted id yet — they update
        # the counters but cannot advance the persisted-id cursor.
        last_event_id: event.id || summary.last_event_id,
        event_count: summary.event_count + 1,
        state: next_state(summary, event),
        input_tokens: summary.input_tokens + input,
        output_tokens: summary.output_tokens + output
    }
  end

  @doc "Derives the session state from its full event list (see moduledoc)."
  @spec state([Event.t()]) :: state()
  def state([]), do: :running
  def state(events), do: Enum.reduce(events, nil, &apply_event(&2, &1)).state

  defp resumed?(%Event{type: "session.started", payload: %{"resumed" => true}}), do: true
  defp resumed?(%Event{}), do: false

  @doc """
  Computes session statistics as a pure fold over the event list:
  token sums (from `llm.response` usage), turn and round counts, a
  per-turn token breakdown, per-tool-call latency (`tool.call` →
  `tool.result` `at` delta), and duration.

  `turns` counts `turn.started` events; sessions predating the turn
  taxonomy count as one turn when they had any LLM activity, and their
  usage lands in turn 1 of `per_turn`.
  """
  @spec stats([Event.t()]) :: map()
  def stats(events) do
    per_turn = per_turn(events)
    input = per_turn |> Enum.map(& &1.input_tokens) |> Enum.sum()
    output = per_turn |> Enum.map(& &1.output_tokens) |> Enum.sum()
    rounds = Enum.count(events, &(&1.type == "llm.response"))
    turn_starts = Enum.count(events, &(&1.type == "turn.started"))

    tool_calls =
      events
      |> Transcript.fold()
      |> Enum.filter(&(&1.kind == :tool))
      |> Enum.map(fn item ->
        %{
          name: item.name,
          tool_use_id: item.tool_use_id,
          latency_ms: item.result && DateTime.diff(item.result.at, item.at, :microsecond) / 1000,
          is_error: (item.result && item.result.is_error) || false
        }
      end)

    %{
      input_tokens: input,
      output_tokens: output,
      turns: if(turn_starts > 0, do: turn_starts, else: min(rounds, 1)),
      rounds: rounds,
      per_turn: per_turn,
      tool_calls: tool_calls,
      duration_ms: duration_ms(events),
      event_count: length(events)
    }
  end

  # Attributes each llm.response's usage to the turn opened by the most
  # recent turn.started (turn 1 for legacy sessions with no turn events).
  defp per_turn(events) do
    {by_turn, _current} =
      Enum.reduce(events, {%{}, 1}, fn
        %Event{type: "turn.started", payload: payload}, {acc, current} ->
          {acc, payload["turn"] || current}

        %Event{type: "llm.response"} = event, {acc, current} ->
          {di, dout} = usage(event)

          acc =
            Map.update(
              acc,
              current,
              %{turn: current, input_tokens: di, output_tokens: dout, rounds: 1},
              fn t ->
                %{
                  t
                  | input_tokens: t.input_tokens + di,
                    output_tokens: t.output_tokens + dout,
                    rounds: t.rounds + 1
                }
              end
            )

          {acc, current}

        _event, acc_current ->
          acc_current
      end)

    by_turn |> Map.values() |> Enum.sort_by(& &1.turn)
  end

  @doc """
  Rebuilds the verbatim OpenAI-dialect message list for a session from its
  event log — the resume primitive (a pure read; starting a process from
  the result is `Stateagent.Agent.resume_session/2`'s job).

  The last `llm.request`'s reconstructed `messages` (see
  `reconstructed_messages/2` — follow-up requests of a turn store only
  their delta) are the history up to that round; if a completed
  (`finish_reason: "stop"`) `llm.response` follows it, its assistant
  message is appended. An unfinished trailing round (e.g. the session was
  cancelled mid-tool-call) is simply truncated at the last request's
  messages. Returns `[]` when no request was ever made.
  """
  @spec rebuild_messages([Event.t()]) :: [map()]
  def rebuild_messages(events) do
    case events |> Enum.filter(&(&1.type == "llm.request")) |> List.last() do
      nil ->
        []

      request ->
        base = reconstructed_messages(events, request)

        response =
          events
          |> Enum.filter(&(&1.type == "llm.response" and &1.id > request.id))
          |> List.last()

        choice =
          response && (get_in(response.payload, ["raw", "choices"]) || []) |> List.first()

        case choice do
          # Tool calls in a final message never ran, as in `Agent.Loop`.
          %{"finish_reason" => "stop", "message" => message} ->
            base ++ [drop_tool_calls(message)]

          _other ->
            base
        end
    end
  end

  @doc """
  An assistant message without its tool calls, for calls that never ran: left
  unanswered, they would make the next request invalid. So would the null
  content that usually comes with them.
  """
  @spec drop_tool_calls(map()) :: map()
  def drop_tool_calls(%{"tool_calls" => _calls} = message) do
    message |> Map.delete("tool_calls") |> Map.put("content", message["content"] || "")
  end

  def drop_tool_calls(message), do: message

  @doc """
  Reconstructs the complete message list one `llm.request` was built from.

  Each turn's first request stores the full history verbatim; follow-up
  rounds of the same turn store only the messages appended since the
  previous request (full histories would make the log quadratic), marked by a `history_truncated` payload
  key. Walking the requests in id order and stitching full histories with
  deltas yields the exact list the wire saw.
  """
  @spec reconstructed_messages([Event.t()], Event.t()) :: [map()]
  def reconstructed_messages(events, %Event{} = request) do
    events
    |> Enum.filter(&(&1.type == "llm.request" and &1.id <= request.id))
    |> Enum.reduce([], fn req, messages ->
      if truncated_omitted_count(req) do
        # Delta follow-up: append the messages added since the previous
        # request's recorded history.
        messages ++ (get_in(req.payload, ["raw", "messages"]) || [])
      else
        case get_in(req.payload, ["raw", "messages"]) do
          messages when is_list(messages) -> messages
          _other -> messages
        end
      end
    end)
  end

  defp truncated_omitted_count(%Event{
         payload: %{"history_truncated" => %{"omitted_messages" => omitted}}
       })
       when is_integer(omitted) and omitted > 0,
       do: omitted

  defp truncated_omitted_count(%Event{}), do: nil

  defp finalize_summary(row) do
    state = backfilled_state(row)

    %{
      session_id: row.session_id,
      started_at: row.started_at,
      last_event_at: row.last_event_at,
      last_event_id: row.last_event_id,
      event_count: row.event_count,
      state: state,
      context_strategy: summary_context_strategy(row),
      input_tokens: row.input_tokens,
      output_tokens: row.output_tokens
    }
  end

  # The same rules as `next_state/2`, read off the newest id of each kind.
  defp backfilled_state(row) do
    resumed_id = row.last_resumed_id || 0
    boundary_id = newest_turn_boundary(row)
    error_id = row.last_error_id || 0

    cond do
      (row.last_ended_id || 0) > resumed_id -> :ended
      error_id > max(boundary_id, resumed_id) -> :error
      true -> newest_turn_state(row, resumed_id, boundary_id)
    end
  end

  defp newest_turn_state(row, resumed_id, boundary_id) do
    terminal_id = row.last_context_integration_terminal_id || 0
    started_id = row.last_context_integration_started_id || 0

    case Enum.max([resumed_id, boundary_id, terminal_id, started_id]) do
      0 -> :running
      ^resumed_id -> :idle
      ^terminal_id -> :idle
      ^started_id -> :running
      id when id == row.last_turn_paused_id -> :paused
      id when id == row.last_turn_completed_id -> completed_state(row.summary_context_count > 0)
      _started_or_extended -> :running
    end
  end

  # A summary-mode turn is over only once its context integration is.
  defp completed_state(summary_context?), do: if(summary_context?, do: :running, else: :idle)

  defp newest_turn_boundary(row) do
    Enum.max([
      row.last_turn_started_id || 0,
      row.last_turn_extended_id || 0,
      row.last_turn_paused_id || 0,
      row.last_turn_completed_id || 0
    ])
  end

  defp next_state(summary, %Event{} = event) do
    cond do
      neutral?(event) -> summary.state
      resumed?(event) -> :idle
      true -> next_state_for_type(summary, event.type)
    end
  end

  # Events that happen inside a turn without ending it.
  defp neutral?(%Event{type: "llm.token"}), do: true
  defp neutral?(%Event{type: "error", payload: %{"stage" => "tool.call"}}), do: true

  defp neutral?(%Event{type: "context.integration." <> _step, payload: %{"trigger" => trigger}}),
    do: trigger not in [nil, "turn_end"]

  defp neutral?(%Event{}), do: false

  defp next_state_for_type(%{state: :ended}, _type), do: :ended
  defp next_state_for_type(_summary, "session.ended"), do: :ended
  defp next_state_for_type(_summary, "error"), do: :error
  defp next_state_for_type(_summary, "turn.paused"), do: :paused

  defp next_state_for_type(%{context_strategy: strategy}, "turn.completed"),
    do: completed_state(strategy == "summary_working_memory")

  defp next_state_for_type(_summary, type) when type in ["turn.started", "turn.extended"],
    do: :running

  # Only a turn boundary or a resume clears an error.
  defp next_state_for_type(%{state: :error}, _type), do: :error
  defp next_state_for_type(_summary, "context.integration.started"), do: :running

  defp next_state_for_type(_summary, type)
       when type in ["context.integration.completed", "context.integration.failed"],
       do: :idle

  defp next_state_for_type(summary, _type), do: summary.state

  defp summary_context_strategy(%{summary_context_count: count}) when count > 0,
    do: "summary_working_memory"

  defp summary_context_strategy(%{full_context_count: count}) when count > 0,
    do: "full_conversation"

  defp summary_context_strategy(_row), do: nil

  defp put_context_strategy(summary, %Event{
         type: "session.started",
         payload: %{"context_strategy" => strategy}
       }),
       do: %{summary | context_strategy: strategy}

  defp put_context_strategy(summary, _event), do: summary

  defp usage(%Event{type: "llm.response", payload: payload}) do
    usage = get_in(payload, ["raw", "usage"]) || %{}
    {usage["prompt_tokens"] || 0, usage["completion_tokens"] || 0}
  end

  defp usage(%Event{}), do: {0, 0}

  defp duration_ms([]), do: nil

  defp duration_ms([first | _] = events) do
    DateTime.diff(List.last(events).at, first.at, :millisecond)
  end
end
