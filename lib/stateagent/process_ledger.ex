defmodule Stateagent.ProcessLedger do
  @moduledoc """
  Durable record of external CLI process trees, and the reaper of the ones
  that outlive their owners.

  `Stateagent.Cancel` handles are registered from the process doing the OS
  work, so a brutally-killed turn task, a crashed session, or a node restart
  makes the handle (and therefore the kill pointer to the `claude`/`codex`
  tree) vanish while the tree itself keeps running and billing. The escape
  hatch is the event spine: `Stateagent.Runner.PortCommand` records every
  spawn as an `os.spawned` event (the "ledger") and its terminal state as an
  `os.reaped` event. This module folds that record back into cleanup:

    * `reap_session/3` — run when a turn task crashes (the registry entries
      died with it) or whenever a session may hold unregistered strays. It
      terminates the recorded trees that are still running, except those a
      live `Cancel` handle still protects.
    * the boot sweep (this GenServer's init) — after a deploy/restart every
      previously spawned tree is an orphan, since sessions are `:temporary`
      and the event log is the record. The sweep reaps them exactly like
      `reap_session/3`, across all sessions.

  ## Never killing a stranger

  Pids are reused, so a pid alone never justifies a signal. A record is acted
  on only when no `os.reaped` event closes it, it carries the process start
  time (`"started_at"`), and the process now holding the pid has that same
  start time and still names the recorded executable. The start time is checked
  again before every signal, since reaping earlier records takes a while.
  Records without a start time are skipped. On Linux the start time includes the
  boot id, so records of an earlier boot, or from before it was stored, never
  match. If `ps` cannot be run, nothing is
  signalled or recorded.

  A record whose process is gone is left open too: background processes it
  started may still run, but nothing leads to them any more (see
  `Stateagent.ProcessTree`).

  Both paths emit `os.reaped` events, so reaping stays observable in the
  event log.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Stateagent.Cancel
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.ProcessTree
  alias Stateagent.Repo

  @spawn_type "os.spawned"
  @reap_type "os.reaped"

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Reaps recorded-but-not-reaped OS trees for `session_id`, bounded by
  `grace_ms` per tree. Skips pids still protected by a live `Cancel` handle
  and records that do not match the process now holding the pid.

  `opts` may carry `:reason` (stored on the emitted `os.reaped` events) and
  `:causation_id`. Returns the reaped records.
  """
  @spec reap_session(String.t(), non_neg_integer(), keyword()) :: [map()]
  def reap_session(session_id, grace_ms, opts \\ []) do
    protected = protected_pids(session_id)

    from(e in Event, where: e.session_id == ^session_id)
    |> open_records()
    |> Enum.reject(&MapSet.member?(protected, &1.os_pid))
    |> reap_entries(grace_ms, opts)
  end

  @doc "Reaps recorded OS trees across every session. Run once at boot."
  @spec sweep_orphans(non_neg_integer(), keyword()) :: [map()]
  def sweep_orphans(grace_ms, opts \\ []) do
    protected = protected_pids_all()

    Event
    |> open_records()
    |> Enum.reject(&MapSet.member?(protected, &1.os_pid))
    |> reap_entries(grace_ms, Keyword.put_new(opts, :reason, :boot_sweep))
  end

  ## Server callbacks

  @impl true
  def init(:ok) do
    safe_sweep()
    {:ok, nil}
  end

  ## Internals

  # Best-effort: a failed sweep must never keep the application from booting.
  # Retries a few times because the boot-time read can lose a brief SQLite
  # lock race with the rest of the starting tree.
  defp safe_sweep(attempts_left \\ 3) do
    sweep_orphans(sweep_grace())
    :ok
  rescue
    _ -> retry_sweep(attempts_left)
  catch
    :exit, _ -> retry_sweep(attempts_left)
  end

  defp retry_sweep(attempts_left) when attempts_left <= 1, do: :ok

  defp retry_sweep(attempts_left) do
    Process.sleep(250)
    safe_sweep(attempts_left - 1)
  end

  defp sweep_grace do
    Application.get_env(:stateagent, :cancel_grace_ms, 2_000)
  end

  # Spawns no os.reaped event has closed and whose process can be identified.
  # A tree that survived its reaping stays open.
  defp open_records(events) do
    rows =
      Repo.all(
        from e in events,
          where: e.type in [@spawn_type, @reap_type],
          order_by: [asc: e.id],
          select: {e.type, e.session_id, e.event_id, e.payload}
      )

    closed =
      for {@reap_type, _session_id, _event_id, payload} <- rows,
          payload["outcome"] != "survived",
          into: MapSet.new(),
          do: payload["spawn_event_id"]

    for {@spawn_type, session_id, event_id, payload} <- rows,
        %{"os_pid" => os_pid, "executable" => executable, "started_at" => started_at} <-
          [payload],
        is_integer(os_pid) and is_binary(executable) and is_binary(started_at),
        event_id not in closed do
      %{
        session_id: session_id,
        os_pid: os_pid,
        executable: executable,
        started_at: started_at,
        event_id: event_id
      }
    end
  end

  defp reap_entries([], _grace_ms, _opts), do: []

  defp reap_entries(entries, grace_ms, opts) do
    reason = to_string(Keyword.get(opts, :reason, :task_crash))

    case ProcessTree.list_processes() do
      {:ok, processes} ->
        entries
        |> Enum.filter(fn record ->
          same_process?(record, processes[record.os_pid]) and
            reap_recorded(record, grace_ms, reason, Keyword.get(opts, :causation_id))
        end)

      {:error, :ps_unavailable} ->
        Logger.warning(
          "#{length(entries)} recorded OS process(es) could not be checked and were left alone"
        )

        []
    end
  end

  @doc false
  @spec same_process?(map(), ProcessTree.identity() | nil) :: boolean()
  def same_process?(_record, nil), do: false

  def same_process?(record, process) do
    executable = Path.basename(record.executable)

    # The name can follow an interpreter: "node /usr/local/bin/codex …".
    record.started_at == process.started_at and
      process.command |> String.split() |> Enum.any?(&(Path.basename(&1) == executable))
  end

  defp protected_pids(session_id) do
    session_id
    |> Cancel.lookup()
    |> Enum.flat_map(&handle_pids/1)
    |> MapSet.new()
  end

  defp protected_pids_all do
    # Every handle currently registered under any session, so a sweep is safe
    # to run even while sessions are live (e.g. from tests or an operator).
    Stateagent.CancelRegistry
    |> Registry.select([{{:"$1", :_, :"$2"}, [], [:"$2"]}])
    |> Enum.flat_map(&handle_pids/1)
    |> MapSet.new()
  end

  # Runner and probe handles label their trees "…:<os_pid>"; other handles
  # (bash tool trees) carry no pid and are skipped.
  defp handle_pids(handle) do
    case Regex.run(~r/:(\d+)\z/, handle.label) do
      [_, pid] -> [String.to_integer(pid)]
      nil -> []
    end
  end

  # Returns whether what became of the tree is known; only then is it recorded.
  defp reap_recorded(record, grace_ms, reason, causation_id) do
    record.os_pid
    |> ProcessTree.terminate(record.started_at)
    |> ProcessTree.reap(grace_ms)
    |> case do
      :dead -> emit_reaped(record, "terminated", reason, causation_id)
      :alive -> emit_reaped(record, "survived", reason, causation_id)
      :unknown -> false
    end
  end

  defp emit_reaped(record, outcome, reason, causation_id) do
    payload = %{
      "os_pid" => record.os_pid,
      "executable" => record.executable,
      "spawn_event_id" => record.event_id,
      "outcome" => outcome,
      "reason" => reason
    }

    _ =
      Events.emit(record.session_id, @reap_type, payload,
        causation_id: causation_id,
        provenance:
          Events.provenance(:harness, "process_ledger",
            executor: Events.actor(:os, "#{record.executable}:#{record.os_pid}")
          )
      )

    true
  end
end
