defmodule Stateagent.Events.Transcript do
  @moduledoc """
  The transcript is a fold over a session's events — nothing else.

  `fold/1` walks the event list in emission order and produces renderable
  items (plain maps tagged by `:kind`):

    * `%{kind: :prompt}` — from `session.started` (`"prompt"`, `"model"`)
    * `%{kind: :resumed}` — from a `session.started` carrying
      `"resumed" => true` (a dead session resurrected under its id)
    * `%{kind: :turn}` — a turn boundary, from `turn.started`; hoisted
      above the user message that opened the turn so the divider reads
      "turn n starts here"
    * `%{kind: :paused}` / `%{kind: :extended}` — a round-budget pause and
      the operator's decision to resume the same turn with more rounds
    * `%{kind: :user}` — a follow-up user message, from `message.user`
    * `%{kind: :assistant}` — the assistant text of an `llm.response`
      (`raw.choices[0].message.content`), skipped when the response
      carried no text (e.g. a pure tool-calls round)
    * `%{kind: :tool}` — from `tool.call`; the matching `tool.result`
      (paired by tool_use_id) is attached under `:result` when it arrives,
      so an unmatched call renders as still running
    * `%{kind: :permission}` — from `permission.check`; created by the
      `"pending"` event, resolved in place (`:status` becomes `:allowed` /
      `:denied`, `:decided_at` set) by the follow-up decision event, so an
      unresolved check renders as awaiting approval
    * `%{kind: :error}` — from `error` events
    * `%{kind: :ended}` — from `session.ended`

  `llm.request`, `llm.token`, and `turn.completed` events carry no
  transcript-level content and are skipped (the raw event feed shows them
  verbatim; per-turn usage lives in `Stateagent.Events.Sessions.stats/1`).
  Because the fold is pure, re-running it over a finished session's log
  *is* replay.

  Every item carries the `event_id` (stable UUID) of the event that
  produced it — the identity the session page's LiveView stream keys DOM
  nodes on, stable across re-folds and live arrivals.

  ## Incremental folding

  `fold/1` is `Enum.reduce(events, init(), &apply/2)` plus a reverse.
  `apply/2` folds one event into an accumulator and reports what changed
  (`{:insert, index, item}` / `{:update, index, item}` in chronological
  order), so live subscribers fold a broadcast event into existing state
  instead of re-folding the log — the permission provenance enrichment
  (execution, resumed) happens on arrival of the `tool.result` /
  `llm.request` that satisfies it, which is the same item enrichment the
  end-of-fold scan produces.
  """

  alias Stateagent.Events.Event

  @type item :: map()

  # Newest-first list of items — the fold accumulator.
  @type acc :: [item()]

  @type change :: {:insert | :update, non_neg_integer(), item()}

  @spec fold([Event.t()]) :: [item()]
  def fold(events) do
    events
    |> Enum.reduce(init(), &drop_changes(apply_event(&2, &1)))
    |> items()
  end

  @doc "The empty transcript accumulator."
  @spec init() :: acc()
  def init, do: []

  @doc """
  Folds one event into the accumulator, returning the updated accumulator
  and the chronological insert/update it produced (empty when the event
  carries no transcript-level content).
  """
  @spec apply_event(acc(), Event.t()) :: {acc(), [change()]}
  def apply_event(acc, %Event{} = event), do: fold_event(event, acc)

  @doc "The chronological items an accumulator represents."
  @spec items(acc()) :: [item()]
  def items(acc), do: Enum.reverse(acc)

  defp drop_changes({acc, _changes}), do: acc

  defp fold_event(
         %Event{type: "session.started", payload: %{"resumed" => true}, at: at} = event,
         acc
       ) do
    insert_at_end(acc, %{
      kind: :resumed,
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{type: "session.started", payload: payload, at: at} = event, acc) do
    insert_at_end(acc, %{
      kind: :prompt,
      text: payload["prompt"],
      model: payload["model"],
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  # The divider belongs visually above the message that opened the turn,
  # but message.user / session.started are emitted just before
  # turn.started — so hoist the divider over an immediately preceding
  # prompt/user item.
  defp fold_event(%Event{type: "turn.started", payload: payload, at: at} = event, acc) do
    divider = %{
      kind: :turn,
      turn: payload["turn"],
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    }

    case acc do
      [%{kind: kind} = opener | rest] when kind in [:prompt, :user] ->
        {[opener, divider | rest], [{:insert, length(rest), divider}]}

      _other ->
        insert_at_end(acc, divider)
    end
  end

  defp fold_event(%Event{type: "message.user", payload: payload, at: at} = event, acc) do
    insert_at_end(acc, %{
      kind: :user,
      text: payload["text"],
      turn: payload["turn"],
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{type: "turn.paused", payload: payload, at: at} = event, acc) do
    insert_at_end(acc, %{
      kind: :paused,
      turn: payload["turn"],
      rounds_used: payload["rounds_used"],
      max_turns: payload["max_turns"],
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{type: "turn.extended", payload: payload, at: at} = event, acc) do
    insert_at_end(acc, %{
      kind: :extended,
      turn: payload["turn"],
      additional_rounds: payload["additional_rounds"],
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{type: "llm.response", payload: payload, at: at} = event, acc) do
    text = response_text(payload)

    if text == "" do
      {acc, []}
    else
      insert_at_end(acc, %{
        kind: :assistant,
        text: text,
        turn: payload["turn"],
        at: at,
        event_id: event.event_id,
        provenance: provenance(event)
      })
    end
  end

  defp fold_event(%Event{type: "tool.call", payload: payload, at: at} = event, acc) do
    codex_item = codex_item(payload)

    insert_at_end(acc, %{
      kind: :tool,
      name: payload["name"] || legacy_codex_tool_name(codex_item),
      input: payload_value(payload, "input", fn -> legacy_codex_tool_input(codex_item) end),
      tool_use_id: payload["id"] || payload["tool_use_id"] || codex_item["id"],
      at: at,
      result: nil,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{type: "tool.result", payload: payload, at: at} = event, acc) do
    codex_item = codex_item(payload)

    result = %{
      content:
        payload_value(payload, "content", fn ->
          legacy_codex_tool_result_content(codex_item)
        end),
      is_error:
        payload_value(payload, "is_error", fn -> legacy_codex_tool_error?(codex_item) end),
      at: at,
      provenance: provenance(event)
    }

    tool_use_id = payload["tool_use_id"] || codex_item["id"]
    {acc, tool_change} = attach_result(acc, tool_use_id, result)
    {acc, exec_changes} = enrich_execution(acc, event)
    {acc, Enum.reject([tool_change | exec_changes], &is_nil/1)}
  end

  defp fold_event(
         %Event{type: "permission.check", payload: %{"status" => "pending"} = payload, at: at} =
           event,
         acc
       ) do
    insert_at_end(acc, %{
      kind: :permission,
      name: payload["name"],
      input: payload["input"],
      tool_use_id: payload["tool_use_id"],
      status: :pending,
      at: at,
      decided_at: nil,
      provenance: provenance(event),
      decision_provenance: nil,
      event_id: event.event_id,
      correlation_id: event.correlation_id,
      decision_event_id: nil,
      execution_provenance: nil,
      execution_result_id: nil,
      result_at: nil,
      resumed_provenance: nil,
      resumed_at: nil
    })
  end

  defp fold_event(%Event{type: "permission.check", payload: payload, at: at} = event, acc) do
    status = if payload["status"] == "allowed", do: :allowed, else: :denied

    resolve_permission(
      acc,
      payload["tool_use_id"],
      status,
      at,
      provenance(event),
      event.event_id,
      event.correlation_id
    )
  end

  # No transcript content of its own, but an llm.request following an
  # approved tool result is the "resumed reasoning" provenance for that
  # permission (matched by correlation + causation, below).
  defp fold_event(%Event{type: "llm.request"} = event, acc), do: enrich_resumed(acc, event)

  defp fold_event(%Event{type: "error", payload: payload, at: at} = event, acc) do
    insert_at_end(acc, %{
      kind: :error,
      payload: payload,
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{type: "session.ended", payload: payload, at: at} = event, acc) do
    insert_at_end(acc, %{
      kind: :ended,
      stop_reason: payload["stop_reason"],
      at: at,
      event_id: event.event_id,
      provenance: provenance(event)
    })
  end

  defp fold_event(%Event{}, acc), do: {acc, []}

  defp insert_at_end(acc, item), do: {[item | acc], [{:insert, length(acc), item}]}

  defp response_text(payload) do
    choice = (get_in(payload, ["raw", "choices"]) || []) |> List.first() || %{}

    get_in(choice, ["message", "content"]) ||
      get_in(payload, ["wire", "item", "text"]) ||
      ""
  end

  # Codex events emitted before the provider exposed Stateagent's stable tool
  # fields retain the complete item under wire.item. Reading that shape here
  # keeps old append-only session logs replayable without rewriting history.
  defp codex_item(payload) do
    case get_in(payload, ["wire", "item"]) do
      item when is_map(item) -> item
      _other -> %{}
    end
  end

  defp payload_value(payload, key, fallback) do
    if Map.has_key?(payload, key), do: payload[key], else: fallback.()
  end

  defp legacy_codex_tool_name(%{"type" => "command_execution"}), do: "command_execution"

  defp legacy_codex_tool_name(%{"type" => "mcp_tool_call"} = item) do
    case {item["server"], item["tool"]} do
      {server, tool} when is_binary(server) and is_binary(tool) -> "#{server}.#{tool}"
      {_server, tool} when is_binary(tool) -> tool
      _other -> "mcp_tool_call"
    end
  end

  defp legacy_codex_tool_name(%{"type" => "web_search"}), do: "web_search"

  defp legacy_codex_tool_input(%{"type" => "command_execution"} = item),
    do: %{"command" => item["command"]}

  defp legacy_codex_tool_input(%{"type" => "mcp_tool_call"} = item),
    do: item["arguments"] || %{}

  defp legacy_codex_tool_input(%{"type" => "web_search"} = item),
    do: %{"query" => item["query"]}

  defp legacy_codex_tool_input(_item), do: nil

  defp legacy_codex_tool_result_content(%{"type" => "command_execution"} = item),
    do: item["aggregated_output"] || ""

  defp legacy_codex_tool_result_content(%{"type" => "mcp_tool_call"} = item),
    do: item["result"] || item["error"] || ""

  defp legacy_codex_tool_result_content(%{"type" => "web_search"} = item),
    do: item["results"] || %{"query" => item["query"]}

  defp legacy_codex_tool_result_content(_item), do: nil

  defp legacy_codex_tool_error?(%{"type" => "command_execution"} = item) do
    exit_code = item["exit_code"]
    (is_integer(exit_code) and exit_code != 0) or item["status"] == "failed"
  end

  defp legacy_codex_tool_error?(%{"type" => "mcp_tool_call"} = item),
    do: not is_nil(item["error"]) or item["status"] == "failed"

  defp legacy_codex_tool_error?(item), do: item["status"] == "failed"

  # `acc` is newest-first; attach to the most recent unresolved call with
  # this tool_use_id. A result with no matching call is dropped (the raw
  # feed still shows it). Returns the updated accumulator plus the
  # chronological update of the tool item it attached to.
  defp attach_result(acc, tool_use_id, result) do
    unmatched? = fn item ->
      not (item.kind == :tool and item.tool_use_id == tool_use_id and is_nil(item.result))
    end

    case Enum.split_while(acc, unmatched?) do
      {_newer, []} ->
        {acc, nil}

      {newer, [tool | older]} ->
        updated = %{tool | result: result}
        acc = newer ++ [updated | older]
        {acc, {:update, length(acc) - 1 - length(newer), updated}}
    end
  end

  # Same shape as attach_result: resolve the most recent pending check with
  # this tool_use_id in place; a decision with no pending check is dropped.
  defp resolve_permission(
         acc,
         tool_use_id,
         status,
         at,
         decision_provenance,
         decision_event_id,
         correlation_id
       ) do
    unmatched? = fn item ->
      not (item.kind == :permission and item.tool_use_id == tool_use_id and
             item.status == :pending)
    end

    case Enum.split_while(acc, unmatched?) do
      {_newer, []} ->
        {acc, []}

      {newer, [perm | older]} ->
        updated = %{
          perm
          | status: status,
            decided_at: at,
            decision_provenance: decision_provenance,
            decision_event_id: decision_event_id,
            correlation_id: correlation_id || perm.correlation_id
        }

        acc = newer ++ [updated | older]
        {acc, [{:update, length(acc) - 1 - length(newer), updated}]}
    end
  end

  # The operator-approved execution this result completes: enrich the
  # matching allowed permission item in place with the executor provenance.
  # The old end-of-fold scan matched the first `tool.result` in event order
  # with the same (tool_use_id, correlation, decision causation); folding in
  # emission order, that is exactly the first result that arrives.
  defp enrich_execution(acc, event) do
    match? = fn item ->
      item.kind == :permission and item.status == :allowed and
        item.tool_use_id == event.payload["tool_use_id"] and
        item.correlation_id == event.correlation_id and
        item.decision_event_id == event.causation_id and
        is_nil(item.execution_result_id)
    end

    case update_first(acc, match?, fn perm ->
           %{
             perm
             | execution_provenance: executed_provenance(provenance(event)),
               execution_result_id: event.event_id,
               result_at: event.at
           }
         end) do
      {acc, nil} -> {acc, []}
      {acc, change} -> {acc, [change]}
    end
  end

  # The reasoning request that resumed after the approved execution.
  defp enrich_resumed(acc, event) do
    match? = fn item ->
      item.kind == :permission and item.execution_provenance != nil and
        item.execution_result_id == event.causation_id and
        item.correlation_id == event.correlation_id
    end

    case update_first(acc, match?, fn perm ->
           %{perm | resumed_provenance: provenance(event), resumed_at: event.at}
         end) do
      {acc, nil} -> {acc, []}
      {acc, change} -> {acc, [change]}
    end
  end

  defp update_first(acc, match?, update) do
    unmatched? = fn item -> not match?.(item) end

    case Enum.split_while(acc, unmatched?) do
      {_newer, []} ->
        {acc, nil}

      {newer, [item | older]} ->
        updated = update.(item)
        acc = newer ++ [updated | older]
        {acc, {:update, length(acc) - 1 - length(newer), updated}}
    end
  end

  defp provenance(event), do: Event.normalized_provenance(event)

  defp executed_provenance(provenance) do
    actor_type = get_in(provenance, ["actor", "type"])
    executor_type = get_in(provenance, ["executor", "type"])
    if actor_type in ["tool", "os"] or executor_type in ["tool", "os"], do: provenance
  end
end
