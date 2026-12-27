defmodule Stateagent.Events.TokenBuffer do
  @moduledoc """
  Batched persistence for high-volume deferred events (streamed `llm.token`
  deltas).

  A streaming turn emits one event per SSE delta chunk; a synchronous
  committed INSERT per delta serializes the single SQLite writer against
  every other session's spine writes. Buffered events are broadcast and
  metered immediately (`Events.emit_token/4` — live subscribers see each
  delta as it arrives), and persisted here in FIFO batches on a size or
  interval flush. Every event still lands with its exact payload and stable
  `event_id`, so the spine stays complete and replayable: batching changes
  WHEN rows are written, not WHAT is recorded.

  Each flush folds the batch into the materialized per-session summaries
  inside the same immediate transaction as the inserts, so counters stay
  consistent with the log. A failed flush keeps its events buffered and
  retries on the next tick; a buffer crash can lose only the not-yet-flushed
  window (sub-second), and a graceful shutdown flushes first (this module
  stops before the Repo in the supervision tree).
  """

  use GenServer

  require Logger

  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions
  alias Stateagent.Repo

  @default_batch_size 100
  @default_flush_interval_ms 250

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Buffers one deferred event (its broadcast already happened).

  Synchronous: when the batch size triggers a flush, the caller waits for
  the batched insert to commit — one bounded wait per batch instead of one
  write per event, and no concurrent transaction on a shared connection.
  """
  @spec add(Event.t()) :: :ok
  def add(%Event{} = event), do: GenServer.call(__MODULE__, {:add, event}, :infinity)

  @doc "Synchronously persists every buffered event, in emission order."
  @spec flush() :: :ok | {:error, term()}
  def flush, do: GenServer.call(__MODULE__, :flush, :infinity)

  @impl true
  def init(_opts) do
    # Without this a supervisor shutdown skips terminate/2 and its flush.
    Process.flag(:trap_exit, true)
    {:ok, %{buffer: [], timer: nil}}
  end

  @impl true
  def handle_call({:add, event}, _from, state) do
    buffer = [event | state.buffer]

    if length(buffer) >= batch_size() do
      {state, _result} = flush_now(%{state | buffer: buffer})
      {:reply, :ok, state}
    else
      {:reply, :ok, %{state | buffer: buffer, timer: state.timer || schedule_flush()}}
    end
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {state, result} = flush_now(state)
    {:reply, result, state}
  end

  @impl true
  def handle_info(:flush, state), do: {:noreply, flush_now(%{state | timer: nil}) |> elem(0)}

  @impl true
  def terminate(_reason, state) do
    _ = flush_now(state)
    :ok
  end

  defp flush_now(state) do
    cancel_timer(state.timer)
    events = Enum.reverse(state.buffer)

    case persist(events) do
      :ok ->
        {%{buffer: [], timer: nil}, :ok}

      {:error, reason} ->
        Logger.error(
          "TokenBuffer flush failed (#{inspect(reason)}); #{length(events)} events remain buffered"
        )

        {%{state | timer: schedule_flush()}, {:error, reason}}
    end
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp schedule_flush, do: Process.send_after(self(), :flush, flush_interval_ms())

  defp persist([]), do: :ok

  defp persist(events) do
    {:ok, :ok} = persist_transaction(events)
    :ok
  rescue
    exception -> {:error, exception}
  end

  defp persist_transaction(events) do
    Repo.transaction(
      fn ->
        # Bases over pre-insert state (backfilling sessions that predate
        # the summary table), then the batch inserts, then one summary
        # fold+write per session with the assigned ids — one atomic
        # write per flush.
        bases = sessions_bases(events)

        {_, returned} =
          Repo.insert_all(Event, Enum.map(events, &event_row/1), returning: [:id, :event_id])

        assigned = Map.new(returned, fn row -> {row.event_id, row.id} end)

        events
        |> Enum.map(fn event -> %{event | id: Map.fetch!(assigned, event.event_id)} end)
        |> then(&(:ok = Sessions.materialize_events!(&1, bases)))
      end,
      mode: :immediate
    )
  end

  defp sessions_bases(events) do
    Sessions.bases(Enum.map(events, & &1.session_id))
  end

  defp event_row(%Event{} = event) do
    %{
      session_id: event.session_id,
      type: event.type,
      payload: event.payload,
      at: event.at,
      event_id: event.event_id,
      causation_id: event.causation_id,
      correlation_id: event.correlation_id,
      provenance: event.provenance
    }
  end

  defp batch_size,
    do: Application.get_env(:stateagent, :token_buffer_batch_size, @default_batch_size)

  defp flush_interval_ms,
    do:
      Application.get_env(
        :stateagent,
        :token_buffer_flush_interval_ms,
        @default_flush_interval_ms
      )
end
