defmodule Stateagent.Tools.SessionHistory do
  @moduledoc """
  Read-only recall over the calling session's event spine and its
  delegation tree.

  Continuous compaction (`summary_working_memory`) prunes verbatim detail
  from the model's window; this tool makes that forgetting reversible. The
  agent can follow a projection entry's `source_event_ids` back to the
  evidence, search its own history, or get a per-turn outline. A parent can
  also read its delegated children's (and their children's) sessions, and a
  child its ancestors', read-only.

  The tool is a thin adapter: scope comes from
  `Stateagent.SessionHistory.Scope.resolve/2` and every operation runs in
  the shared query layer `Stateagent.SessionHistory`.

  Operations (`"operation"`):

    * `outline` — one line per turn: turn number, user message head, event
      counts by type, final answer head.
    * `search` — `pattern` (substring by default, `regex: true` for a
      regular expression; case-insensitive unless `case_sensitive: true`),
      optional `types` and `from_turn`/`to_turn` → matching event ids with
      short snippets.
    * `read` — `event_ids` (or `event_id`) or a `turn` → verbatim content.
    * `scope` — the sessions this session may read (self, ancestors,
      descendants) with their delegation ids.

  `scope: "tree"` queries every session in scope; `session_ids` picks
  specific ones. The default is this session only, except reads by event
  id, which look across the whole scope.

  Guarantees:

    * **Delegation-tree scope from durable records.** The calling session
      comes from the tool context's `:session_id`, never from input, and its
      tree is resolved from harness-written delegation events. A
      `session_ids` value can only narrow that scope: an unrelated session,
      a sibling or a cousin is reported as not found, exactly like a
      nonexistent one. See `Stateagent.SessionHistory.Scope` for what an
      ancestor shows.
    * **Read-only.** Wraps `Stateagent.Events.list_session/2`; never emits.
      The surrounding `tool.call`/`tool.result` events come from the loop
      like every other tool.
    * **Bounded.** Per-call output bytes, result count, and a per-turn call
      budget (counted from this turn's `tool.call` events on the spine) are
      capped; see `config/0`. Configure with
      `config :stateagent, Stateagent.Tools.SessionHistory, max_bytes: ...,
      max_results: ..., calls_per_turn: ..., snippet_bytes: ..., max_depth: ...,
      max_sessions: ...`.
    * **Redacted, untrusted.** Payloads pass through `Stateagent.Redaction`
      before rendering, and every result — a child's output included — is
      wrapped as non-instructional, untrusted reference data, under the same
      caps.
    * **No noise.** `llm.token` and raw `llm.request` wire payloads (plus the
      integrator's `context.integration.request`) are excluded unless named
      explicitly in `types`. This tool's own calls and results are skipped
      by `outline`, `search`, and turn reads so results do not nest.
  """

  @behaviour Stateagent.Tool

  alias Stateagent.Events
  alias Stateagent.SessionHistory
  alias Stateagent.SessionHistory.Scope

  @name "session_history"
  @operations ~w(outline search read scope)
  @scopes ~w(self tree)

  @defaults [
    max_bytes: 16_000,
    max_results: 20,
    calls_per_turn: 8,
    snippet_bytes: 240,
    max_depth: 8,
    max_sessions: 32
  ]

  @impl true
  def name, do: @name

  @impl true
  def description do
    "Read-only recall over this session's event history and its delegation tree " <>
      "(the sessions you delegated to, and the sessions that delegated to you). " <>
      "Use it to recover verbatim detail that the context projection summarized away, " <>
      "for example by reading the source_event_ids of a projection entry, or to inspect " <>
      "what a delegated child did. Operations: outline (one line per turn), search " <>
      "(pattern → event ids + snippets), read (event ids or a turn → verbatim content), " <>
      "scope (list readable sessions). Defaults to this session; pass scope \"tree\" or " <>
      "session_ids to include others. Output is capped and calls per turn are limited."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "operation" => %{
          "type" => "string",
          "enum" => @operations,
          "description" => "outline, search, read, or scope"
        },
        "scope" => %{
          "type" => "string",
          "enum" => @scopes,
          "description" =>
            "self (default): this session only; tree: this session, its ancestors, and its descendants"
        },
        "session_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Specific sessions from this session's delegation tree (see the scope operation)"
        },
        "pattern" => %{
          "type" => "string",
          "description" => "search: text to find (substring unless regex is true)"
        },
        "regex" => %{
          "type" => "boolean",
          "description" => "search: treat pattern as a regular expression (default false)"
        },
        "case_sensitive" => %{
          "type" => "boolean",
          "description" => "search: match case exactly (default false)"
        },
        "types" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "search/outline/read-by-turn: only these event types (e.g. message.user, tool.result, llm.response)"
        },
        "from_turn" => %{"type" => "integer", "description" => "outline/search: first turn"},
        "to_turn" => %{"type" => "integer", "description" => "outline/search: last turn"},
        "event_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "read: event ids (e.g. a projection entry's source_event_ids)"
        },
        "event_id" => %{"type" => "string", "description" => "read: a single event id"},
        "turn" => %{
          "type" => "integer",
          "description" => "read: every event of this turn (of one session)"
        },
        "max_bytes" => %{
          "type" => "integer",
          "description" => "Output byte cap for this call (cannot exceed the configured cap)"
        },
        "max_results" => %{
          "type" => "integer",
          "description" =>
            "Result cap for search hits / outline turns (cannot exceed the configured cap)"
        }
      },
      "required" => ["operation"]
    }
  end

  @impl true
  def requires_approval?, do: false

  @doc "Effective caps: application config merged over the defaults."
  @spec config() :: keyword()
  def config do
    Keyword.merge(@defaults, Application.get_env(:stateagent, __MODULE__, []))
  end

  @impl true
  def run(input, context) when is_map(input) do
    config = config()

    with {:ok, session_id} <- require_session(Keyword.get(context, :session_id)),
         {:ok, operation} <- fetch_operation(input),
         {:ok, scope_mode} <- fetch_scope(input),
         {:ok, session_ids} <- fetch_session_ids(input),
         {:ok, types} <- prefix(SessionHistory.validate_types(input["types"])),
         :ok <- check_budget(session_id, config[:calls_per_turn]) do
      # Scope comes only from the context's session and durable delegation
      # records; input can narrow it (session_ids), never widen it.
      scope =
        Scope.resolve(session_id,
          max_depth: config[:max_depth],
          max_sessions: config[:max_sessions]
        )

      sessions =
        cond do
          session_ids != nil -> session_ids
          scope_mode == "tree" -> Scope.session_ids(scope)
          true -> nil
        end

      opts =
        [
          sessions: sessions,
          types: types,
          exclude_tools: [@name],
          snippet_bytes: config[:snippet_bytes],
          max_bytes: clamp(input["max_bytes"], config[:max_bytes]),
          max_results: clamp(input["max_results"], config[:max_results])
        ] ++ operation_opts(input)

      with {:ok, body} <- prefix(operate(operation, scope, opts)) do
        {:ok,
         SessionHistory.wrap("#{@name} #{operation}", body,
           origin: origin(scope, operation, opts)
         )}
      end
    end
  end

  def run(_input, _context), do: {:error, "invalid input for tool session_history"}

  defp operate("outline", scope, opts), do: SessionHistory.outline(scope, opts)
  defp operate("search", scope, opts), do: SessionHistory.search(scope, opts)
  defp operate("read", scope, opts), do: SessionHistory.read(scope, opts)
  defp operate("scope", scope, _opts), do: {:ok, SessionHistory.describe(scope)}

  defp operation_opts(input) do
    [
      pattern: input["pattern"],
      regex: input["regex"],
      case_sensitive: input["case_sensitive"],
      from_turn: integer(input["from_turn"]),
      to_turn: integer(input["to_turn"]),
      turn: integer(input["turn"]),
      event_ids: input["event_ids"] || input["event_id"]
    ]
  end

  # Names what the wrapped data may contain: only this session, or also
  # other sessions of its tree (any multi-session target, a read by event
  # id, which defaults to the whole scope, and the scope listing).
  defp origin(%Scope{entries: [_self]}, _operation, _opts), do: "this session's event history"

  defp origin(scope, operation, opts) do
    spans_tree? =
      opts[:sessions] not in [nil, [scope.self]] or operation == "scope" or
        (operation == "read" and is_nil(opts[:turn]) and is_nil(opts[:sessions]))

    if spans_tree?,
      do: "the event history of this session and its delegation tree",
      else: "this session's event history"
  end

  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: nil

  defp prefix({:error, message}), do: {:error, "#{@name}: #{message}"}
  defp prefix(ok), do: ok

  defp require_session(id) when is_binary(id) and id != "", do: {:ok, id}
  defp require_session(_), do: {:error, "session_history requires a session context"}

  defp fetch_operation(%{"operation" => op}) when op in @operations, do: {:ok, op}

  defp fetch_operation(_),
    do: {:error, "session_history: operation must be one of #{Enum.join(@operations, ", ")}"}

  defp fetch_scope(%{"scope" => scope}) when scope in @scopes, do: {:ok, scope}
  defp fetch_scope(%{"scope" => nil}), do: {:ok, "self"}

  defp fetch_scope(%{"scope" => _}),
    do: {:error, "session_history: scope must be one of #{Enum.join(@scopes, ", ")}"}

  defp fetch_scope(_), do: {:ok, "self"}

  defp fetch_session_ids(%{"session_ids" => ids}) when is_list(ids) and ids != [] do
    if Enum.all?(ids, &is_binary/1),
      do: {:ok, ids},
      else: {:error, "session_history: session_ids must be strings"}
  end

  defp fetch_session_ids(%{"session_ids" => ids}) when ids in [nil, []], do: {:ok, nil}

  defp fetch_session_ids(%{"session_ids" => _}),
    do: {:error, "session_history: session_ids must be a list"}

  defp fetch_session_ids(_), do: {:ok, nil}

  # The loop persists this call's `tool.call` before running the tool, so the
  # count since the latest `turn.started` includes the current call. The
  # budget is per calling session, whichever sessions the call reads.
  defp check_budget(session_id, budget) do
    used =
      session_id
      |> Events.list_session(types: ["turn.started", "tool.call"])
      |> Enum.reverse()
      |> Enum.take_while(&(&1.type != "turn.started"))
      |> Enum.count(&(&1.payload["name"] == @name))

    if used > budget do
      {:error,
       "session_history: per-turn call budget exhausted (#{budget} calls). " <>
         "Answer with what you have, or continue next turn."}
    else
      :ok
    end
  end

  defp clamp(value, cap) when is_integer(value) and value > 0, do: min(value, cap)
  defp clamp(_value, cap), do: cap
end
