defmodule Stateagent.Events do
  @moduledoc """
  The event spine: the single door every action in the system walks through.

  **The loop emits; everything else subscribes.** `emit/3` does exactly three
  things, in this order:

    1. appends the event to the append-only `events` table
    2. fires the `[:stateagent, :event, :emitted]` telemetry event
       (with `:type` in the metadata, feeding the LiveDashboard counter)
    3. broadcasts the persisted event on `Phoenix.PubSub` (`Stateagent.PubSub`) to the
       per-session topic `"session:<session_id>"` and the firehose topic
       `"events:firehose"`, as `{:stateagent_event, %Event{}}`

  Persistence happens before publication, so live subscribers receive the
  same durable row (including its database `id`) that `emit/3` returns.
  Everything else — the observatory, the console logger, metrics,
  transcripts — is a subscriber or a fold over `list_session/1`.

  This context is append-only by design: there are no update or delete
  functions, and none should be added.

  Persistence folds each event into the materialized per-session summaries
  (see `Stateagent.Events.Sessions`) inside the insert's transaction.
  High-volume `llm.token` events (one per streamed SSE delta chunk) are
  *batched* on the write side: `emit_token/4` broadcasts each delta
  immediately and `Stateagent.Events.TokenBuffer` persists them in FIFO
  batches — the spine stays complete and replayable, only the write timing
  changes. The remaining volume guards live in the subscribers — the
  firehose page excludes tokens by default and the session page folds
  broadcasts incrementally (see the Observatory LiveViews).
  """

  import Ecto.Query

  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions
  alias Stateagent.Events.TokenBuffer
  alias Stateagent.Repo

  @pubsub Stateagent.PubSub
  @firehose_topic "events:firehose"

  @doc """
  Emits an event: append to the event log, telemetry, then PubSub broadcast
  (session topic + firehose).

  `type` is a string from `Event.types/0` (atoms are normalized to strings).
  `payload` is an arbitrary map; raw wire payloads go in verbatim. `emit/4`
  accepts `:provenance`, `:causation_id`, and `:correlation_id`. The stable
  UUID `event_id` is assigned before broadcast so live and persisted events
  carry the same causal identity. `emit/3` remains available for legacy and
  test producers and stores NULL provenance, surfaced explicitly by
  `Event.normalized_provenance/1`.

  The insert and the fold into the materialized per-session summary
  (`Sessions.apply_event/2`) happen in one immediate transaction — the
  broadcast fires only after both commit.

  Returns `{:ok, %Event{}}` (the persisted event) or `{:error, changeset}`
  if the event is invalid — in which case nothing is fired or broadcast.
  """
  @spec emit(String.t(), String.t() | atom(), map(), keyword()) ::
          {:ok, Event.t()} | {:error, Ecto.Changeset.t()}
  def emit(session_id, type, payload \\ %{}, opts \\ []) when is_map(payload) do
    case Repo.transaction(fn ->
           base = Sessions.materialized_summary(session_id)

           case event_changeset(session_id, type, payload, opts) |> Repo.insert() do
             {:ok, event} ->
               Sessions.write_applied(base, event)
               event

             {:error, changeset} ->
               Repo.rollback({:error, changeset})
           end
         end) do
      {:ok, event} ->
        publish(event)
        {:ok, event}

      {:error, {:error, changeset}} ->
        {:error, changeset}
    end
  end

  @doc """
  Emits a high-volume event (streamed `llm.token` deltas): telemetry and
  PubSub broadcast immediately, persistence deferred to
  `TokenBuffer`'s next batched flush. The returned event carries no
  persisted `id` yet (nil) — its stable `event_id` is the identity
  subscribers key on. Falls back to the synchronous `emit/4` path when
  batching is disabled (tests) or the buffer is not running.
  """
  @spec emit_token(String.t(), String.t() | atom(), map(), keyword()) ::
          {:ok, Event.t()} | {:error, Ecto.Changeset.t()}
  def emit_token(session_id, type, payload \\ %{}, opts \\ []) when is_map(payload) do
    if batching_enabled?() and GenServer.whereis(TokenBuffer) do
      event = struct!(Event, event_attrs(session_id, type, payload, opts))
      publish(event)
      TokenBuffer.add(event)
      {:ok, event}
    else
      emit(session_id, type, payload, opts)
    end
  end

  defp batching_enabled?, do: Application.get_env(:stateagent, :llm_token_batching, true)

  @doc "Atomically persists an ordered event batch before publishing any member."
  @spec emit_batch([{String.t(), String.t() | atom(), map(), keyword()}]) ::
          {:ok, [Event.t()]} | {:error, term()}
  def emit_batch([]), do: {:ok, []}

  def emit_batch(events) when is_list(events) do
    case Repo.transaction(fn ->
           # Pre-insert summary bases (backfilling sessions that predate the
           # table), before any member insert lands.
           bases =
             Sessions.bases(
               Enum.map(events, fn {session_id, _type, _payload, _opts} -> session_id end)
             )

           persisted =
             Enum.map(events, fn {session_id, type, payload, opts} ->
               insert_batch_event(session_id, type, payload, opts)
             end)

           Sessions.materialize_events!(persisted, bases)
           persisted
         end) do
      {:ok, persisted} ->
        Enum.each(persisted, &publish/1)
        {:ok, persisted}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp insert_batch_event(session_id, type, payload, opts) do
    case event_changeset(session_id, type, payload, opts) |> Repo.insert() do
      {:ok, event} -> event
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc false
  def event_changeset(session_id, type, payload, opts) do
    Event.changeset(%Event{}, event_attrs(session_id, type, payload, opts))
  end

  @doc false
  def publish_committed(events) when is_list(events) do
    Enum.each(events, &publish/1)
    :ok
  end

  defp event_attrs(session_id, type, payload, opts) do
    %{
      session_id: session_id,
      type: to_string(type),
      payload: payload,
      at: DateTime.utc_now(),
      event_id: Keyword.get_lazy(opts, :event_id, &Ecto.UUID.generate/0),
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      provenance: Keyword.get(opts, :provenance)
    }
  end

  defp publish(event) do
    :telemetry.execute([:stateagent, :event, :emitted], %{count: 1}, %{
      type: event.type,
      session_id: event.session_id
    })

    Phoenix.PubSub.broadcast(
      @pubsub,
      session_topic(event.session_id),
      {:stateagent_event, event}
    )

    Phoenix.PubSub.broadcast(@pubsub, @firehose_topic, {:stateagent_event, event})

    :ok
  end

  @doc "Builds the versioned provenance envelope used by normalized events."
  def provenance(actor_type, actor_id, opts \\ []) do
    %{
      "schema_version" => 1,
      "actor" => actor(actor_type, actor_id),
      "initiated_by" => Keyword.get(opts, :initiated_by, actor(actor_type, actor_id))
    }
    |> maybe_put("executor", Keyword.get(opts, :executor))
    |> maybe_put("runner", Keyword.get(opts, :runner))
  end

  @doc "Builds an actor identity for a provenance envelope."
  def actor(type, id), do: %{"type" => to_string(type), "id" => to_string(id)}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc """
  Returns all events for a session, in emission order (ascending global id).
  The session transcript is a fold over this list; replay is a re-walk of it.
  """
  @spec list_session(String.t()) :: [Event.t()]
  def list_session(session_id) do
    Repo.all(from e in Event, where: e.session_id == ^session_id, order_by: [asc: e.id])
  end

  @doc """
  Like `list_session/1`, but filters event types in the query, so
  high-volume or wire-payload rows are never loaded. Used by read-only
  recall (`Stateagent.SessionHistory`).

    * `exclude_types: ["llm.token", "llm.request"]` drops those types.
    * `types: ["delegation.requested", ...]` keeps only those types.
  """
  @spec list_session(String.t(), keyword()) :: [Event.t()]
  def list_session(session_id, opts) do
    query = from e in Event, where: e.session_id == ^session_id, order_by: [asc: e.id]

    query =
      case Keyword.get(opts, :exclude_types, []) do
        [] -> query
        excluded -> where(query, [e], e.type not in ^excluded)
      end

    query =
      case Keyword.fetch(opts, :types) do
        {:ok, types} when is_list(types) -> where(query, [e], e.type in ^types)
        :error -> query
      end

    Repo.all(query)
  end

  @doc """
  The distinct sessions, among `session_ids`, that hold at least one of
  `event_ids`. Lets a reader load only the spines it needs.
  """
  @spec sessions_holding([String.t()], [String.t()]) :: [String.t()]
  def sessions_holding([], _session_ids), do: []
  def sessions_holding(_event_ids, []), do: []

  def sessions_holding(event_ids, session_ids) when is_list(event_ids) and is_list(session_ids) do
    Repo.all(
      from e in Event,
        where: e.event_id in ^event_ids and e.session_id in ^session_ids,
        distinct: true,
        select: e.session_id
    )
  end

  @doc """
  The distinct sessions holding a delegation event of one of `types` whose
  payload names `child_session_id` as its child (`$.child.session_id`).

  These are only *candidate* parents for delegation-tree scoping: callers
  must confirm the edge by folding the candidate's own delegation events.
  """
  @spec list_delegation_parent_candidates(String.t(), [String.t()]) :: [String.t()]
  def list_delegation_parent_candidates(child_session_id, types)
      when is_binary(child_session_id) and is_list(types) do
    Repo.all(
      from e in Event,
        where:
          e.type in ^types and e.session_id != ^child_session_id and
            fragment("json_extract(?, '$.child.session_id') = ?", e.payload, ^child_session_id),
        distinct: true,
        select: e.session_id,
        order_by: e.session_id
    )
  end

  @doc """
  Returns the events of a session in the persisted-id range
  `(after_id, upto_id]`, ascending — the bounded catch-up window a live
  subscriber folds when a broadcast announces a cursor beyond its next
  expected id. Token rows can be excluded (`exclude_tokens: true`) to ride
  the `(session_id, id) WHERE type != 'llm.token'` partial index, since
  deferred token broadcasts were already folded live.
  """
  @spec list_session_range(String.t(), keyword()) :: [Event.t()]
  def list_session_range(session_id, opts \\ []) do
    after_id = Keyword.fetch!(opts, :after_id)
    upto_id = Keyword.fetch!(opts, :upto_id)
    exclude_tokens? = Keyword.get(opts, :exclude_tokens, false)

    query =
      from(e in Event,
        where: e.session_id == ^session_id and e.id > ^after_id and e.id <= ^upto_id,
        order_by: [asc: e.id]
      )

    query = if exclude_tokens?, do: where(query, [e], e.type != "llm.token"), else: query

    Repo.all(query)
  end

  @doc """
  The stable `event_id` (UUID) of a session's most recent event, or `nil`
  for a session with no events — reading one row instead of the whole log.
  """
  @spec latest_event_id(String.t()) :: String.t() | nil
  def latest_event_id(session_id) do
    Repo.one(
      from(e in Event,
        where: e.session_id == ^session_id,
        order_by: [desc: e.id],
        limit: 1,
        select: e.event_id
      )
    )
  end

  @doc """
  Returns one bounded page of persisted events for session presentation.

  Pages are selected newest-first with the exclusive persisted-id cursor
  `:before_id`, then returned in ascending id order for rendering. Pass
  `include_tokens: false` to exclude `llm.token` rows before applying `:limit`.
  """
  @spec page_session(String.t(), keyword()) :: %{
          events: [Event.t()],
          has_more?: boolean(),
          next_cursor: integer() | nil
        }
  def page_session(session_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    before_id = Keyword.get(opts, :before_id)
    include_tokens? = Keyword.get(opts, :include_tokens, true)

    query =
      from e in Event,
        where: e.session_id == ^session_id,
        order_by: [desc: e.id],
        limit: ^(limit + 1)

    query = if before_id, do: where(query, [e], e.id < ^before_id), else: query
    query = if include_tokens?, do: query, else: where(query, [e], e.type != "llm.token")

    rows = Repo.all(query)
    page = Enum.take(rows, limit)

    %{
      events: Enum.reverse(page),
      has_more?: length(rows) > limit,
      next_cursor: page |> List.last() |> then(&(&1 && &1.id))
    }
  end

  @doc "Returns durable delegation requests for one recursion tree in emission order."
  @spec list_delegation_tree_requests(String.t()) :: [Event.t()]
  def list_delegation_tree_requests(tree_id) when is_binary(tree_id) do
    Repo.all(
      from e in Event,
        where:
          e.type == "delegation.requested" and
            fragment("json_extract(?, '$.limits.tree_id') = ?", e.payload, ^tree_id),
        order_by: [asc: e.id]
    )
  end

  @doc "Subscribes the caller to a single session's events."
  @spec subscribe_session(String.t()) :: :ok | {:error, term()}
  def subscribe_session(session_id) do
    Phoenix.PubSub.subscribe(@pubsub, session_topic(session_id))
  end

  @doc """
  Removes the caller's subscription to a single session's events.

  Idempotent: unsubscribing from a topic with no active subscription is a no-op.
  """
  @spec unsubscribe_session(String.t()) :: :ok
  def unsubscribe_session(session_id) do
    Phoenix.PubSub.unsubscribe(@pubsub, session_topic(session_id))
  end

  @doc "Subscribes the caller to the firehose (every event from every session)."
  @spec subscribe_firehose() :: :ok | {:error, term()}
  def subscribe_firehose do
    Phoenix.PubSub.subscribe(@pubsub, @firehose_topic)
  end

  @doc "The PubSub topic for a single session."
  @spec session_topic(String.t()) :: String.t()
  def session_topic(session_id), do: "session:#{session_id}"

  @doc "The PubSub topic carrying every event."
  @spec firehose_topic() :: String.t()
  def firehose_topic, do: @firehose_topic
end
