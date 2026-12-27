defmodule Stateagent.ProcessTree do
  @moduledoc """
  Best-effort OS process-tree enumeration and signaling — the mechanism
  behind graceful cancellation of shell work (see `Stateagent.Cancel` and
  `Stateagent.Tools.Bash`).

  ## Why a tree walk, not a process-group kill

  The textbook unix approach is to spawn the shell in its own session /
  process group (`setsid`) and signal the whole group via the negative
  pgid. That is unavailable here for two reasons: macOS ships no
  `setsid(1)` binary, and `Port.open/2` offers no `setsid`/`setpgid`
  option on the spawned child. So instead this module enumerates the tree
  rooted at a pid — one `ps -ax` listing, then a BFS over the parent→child
  edges — and signals the captured pids in bulk.

  ## Why the tree is captured at signal time (the token)

  `terminate/2` captures the tree and signals it in one step, returning an
  opaque **token** that `alive?/1`, `kill/1`, and `reap/2` consume. Signaling
  the captured processes (rather than re-walking from the root later)
  matters: once the root dies, orphaned children are re-parented to pid 1 and
  a fresh walk from the root finds nothing — exactly the processes we must
  still kill. The price is a small race window: a child spawned between the
  listing and signal delivery can slip through. That window is probably
  milliseconds, and it is the reason callers terminate while the root is still
  alive — i.e. BEFORE the thing that kills the root (port close, brutal kill
  of the owning BEAM process).

  Note that explicit signaling is *always* needed: an Erlang port neither
  kills nor signals its OS child on `Port.close/1` nor when the port owner
  dies (verified empirically), so a brutal-killed BEAM task chain leaves
  the whole tree running unless something signals it.

  ## Never signalling a stranger

  Pids are reused, so a process is identified by its pid plus its start time.
  Callers read the root's start time right after the spawn (`started_at/1`)
  and pass it to `terminate/2`; the token holds pid and start time of every
  member, from one listing. SIGTERM and SIGKILL go only to members a listing
  made just before still shows with the same start time. `ps` reports whole
  seconds, so a pid reused within the same second cannot be told apart.

  ### Start times on Linux

  macOS stores a process's start time. Linux stores the time since boot, and
  `ps` adds the boot time from `/proc/stat` (`btime`), which moves whenever the
  system clock is stepped. So on Linux `btime` is subtracted again, and the
  boot id makes the result unique across reboots. `btime` is read before and
  after each listing, which is repeated if it changed. If `btime` or the boot
  id cannot be read, that counts as `ps` not running (see below).

  ## When the root cannot be found

  An unlisted root says nothing about its children: a shell can exit and
  leave background processes running, which then belong to pid 1.
  `terminate/2` returns `{:error, :root_gone}` for it and
  `{:error, :unidentified}` when the start time was never known (with a warning
  if the pid is still in use), in both cases without signalling anything. `liveness/1` and `reap/2` report
  `:unknown` for them, never `:dead`. **Finding and stopping such orphans is
  not supported**; callers must not claim that they are gone.

  ## Semantics

  All functions tolerate already-dead targets: signaling a dead pid is a
  no-op (`kill(1)` errors are swallowed). macOS and Linux only (`ps`/`kill`
  CLI semantics).

  ## When `ps` cannot run

  `ps` may be missing, or refused by an OS sandbox. A refused exec can look
  like an empty listing, so every listing must include this VM's own pid to
  count as an answer. Without an answer nothing is signalled, a warning is
  logged, `terminate/2` and `list_processes/0` return
  `{:error, :ps_unavailable}` and `liveness/1` returns `:unknown`, so "could
  not look" is never taken for "not running".
  """

  require Logger

  @type os_pid :: pos_integer()

  @typedoc """
  When a process started, in whole seconds. Only compare it for equality: it is
  an ISO 8601 UTC time on macOS and `"<boot id>+<seconds since boot>"` on Linux.
  """
  @type started_at :: String.t()

  @typedoc "The processes `terminate/2` signalled, or why it signalled none."
  @opaque token :: {:ok, [{os_pid(), started_at()}]} | {:error, reason()}
  @type reason :: :root_gone | :unidentified | :ps_unavailable

  @typedoc "One process: its parent, when it started and its command line."
  @type identity :: %{parent: os_pid() | 0, started_at: started_at(), command: String.t()}

  @poll_interval_ms 20
  @kill_wait_ms 500
  @attempts 3
  @retry_ms 50

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
  @process_line ~r/^\s*(\d+)\s+(\d+)\s+[A-Z][a-z]{2}\s+([A-Z][a-z]{2})\s+(\d{1,2})\s+(\d\d:\d\d:\d\d)\s+(\d{4})(?:\s+(.*))?$/

  @doc """
  Graceful stop: captures the tree of the process `root_pid` that started at
  `started_at` and SIGTERMs every member. Returns the token for `alive?/1`,
  `kill/1` and `reap/2`. Without a start time, or when the pid is gone or now
  belongs to another process, nothing is signalled.
  """
  @spec terminate(os_pid() | nil, started_at() | nil) :: token()
  def terminate(root_pid, started_at) when is_integer(root_pid) and is_binary(started_at) do
    with {:ok, processes} <- list_processes() do
      case processes do
        %{^root_pid => %{started_at: ^started_at}} ->
          members = members(root_pid, processes)
          signal(members, "TERM")
          {:ok, members}

        _other ->
          {:error, :root_gone}
      end
    end
  end

  def terminate(nil, _started_at), do: {:error, :unidentified}

  def terminate(root_pid, nil) do
    # Usually it had exited before its start time could be read.
    with {:ok, %{^root_pid => _process}} <- ps(["-p", "#{System.pid()},#{root_pid}"]) do
      Logger.warning(
        "process #{root_pid} was not stopped: its start time could not be read when it " <>
          "was spawned, so it cannot be told from a later process with the same pid"
      )
    end

    {:error, :unidentified}
  end

  defp members(root_pid, processes) do
    children = Enum.group_by(processes, fn {_pid, p} -> p.parent end, &elem(&1, 0))

    for {pid, true} <- bfs([root_pid], children, %{}), do: {pid, processes[pid].started_at}
  end

  @doc """
  Every running process, by pid, with the start time and command line that
  tell it apart from a later process reusing the pid.
  """
  @spec list_processes() :: {:ok, %{os_pid() => identity()}} | {:error, :ps_unavailable}
  def list_processes, do: ps(["-ax"])

  @doc """
  The start time of a running process, or `nil` if it is gone or cannot be
  checked. Tries a few times when `ps` fails: without a start time the process
  can never be signalled.
  """
  @spec started_at(os_pid() | nil) :: started_at() | nil
  def started_at(nil), do: nil
  def started_at(os_pid), do: started_at(os_pid, @attempts)

  defp started_at(os_pid, attempts_left) do
    case ps(["-p", "#{System.pid()},#{os_pid}"]) do
      {:ok, processes} ->
        with %{started_at: started_at} <- processes[os_pid], do: started_at

      {:error, :ps_unavailable} when attempts_left > 1 ->
        Process.sleep(@retry_ms)
        started_at(os_pid, attempts_left - 1)

      {:error, :ps_unavailable} ->
        nil
    end
  end

  @doc false
  # Lines look like "  354     1 Fri Dec  5 09:00:26 2025     /bin/sh -c x"; macOS
  # and Linux differ only in padding.
  @spec parse_processes(String.t()) :: %{os_pid() => identity()}
  def parse_processes(output) do
    for line <- String.split(output, "\n", trim: true),
        [_, pid, parent, month, day, time, year | command] <- [Regex.run(@process_line, line)],
        index = Enum.find_index(@months, &(&1 == month)),
        into: %{} do
      date = Enum.map_join([index + 1, day], "-", &String.pad_leading("#{&1}", 2, "0"))

      {String.to_integer(pid),
       %{
         parent: String.to_integer(parent),
         started_at: "#{year}-#{date}T#{time}Z",
         command: command |> List.first("") |> String.trim()
       }}
    end
  end

  @doc "Whether any process captured in `token` is, or may still be, running."
  @spec alive?(token() | nil) :: boolean()
  def alive?({:ok, _members} = token), do: liveness(token) != :dead
  # Nothing was captured, so there is nothing to wait for or to kill.
  def alive?(_token), do: false

  @doc """
  Whether the captured tree is still running. `:unknown` when that cannot be
  checked, or when no tree was captured.
  """
  @spec liveness(token()) :: :alive | :dead | :unknown
  def liveness({:error, _reason}), do: :unknown

  def liveness({:ok, members}) do
    case running(members) do
      {:ok, []} -> :dead
      {:ok, _running} -> :alive
      {:error, :ps_unavailable} -> :unknown
    end
  end

  # The members still running as the same process they were when captured.
  defp running([]), do: {:ok, []}

  defp running(members) do
    pids = Enum.map_join(members, ",", &(&1 |> elem(0) |> Integer.to_string()))

    with {:ok, processes} <- ps(["-p", "#{System.pid()},#{pids}"]) do
      {:ok,
       Enum.filter(members, fn {pid, started_at} ->
         match?(%{^pid => %{started_at: ^started_at}}, processes)
       end)}
    end
  end

  @doc "SIGKILLs every process captured in `token` that is still running. Never raises."
  @spec kill(token() | nil) :: :ok
  def kill({:ok, members}) do
    case running(members) do
      {:ok, running} -> signal(running, "KILL")
      {:error, :ps_unavailable} -> :ok
    end
  end

  def kill(_token), do: :ok

  @doc """
  Waits up to `grace_ms` for the tree captured in `token` to die, then
  SIGKILLs whatever survived. Returns what became of it, as `liveness/1`
  does. The grace window is bounded, never the caller.
  """
  @spec reap(token(), timeout()) :: :alive | :dead | :unknown
  def reap({:error, _reason}, _grace_ms), do: :unknown

  def reap({:ok, members}, grace_ms),
    do: do_reap(members, System.monotonic_time(:millisecond) + grace_ms)

  defp do_reap(members, deadline) do
    case running(members) do
      {:ok, []} ->
        :dead

      {:ok, running} ->
        if System.monotonic_time(:millisecond) >= deadline do
          signal(running, "KILL")
          await_killed(running, System.monotonic_time(:millisecond) + @kill_wait_ms)
        else
          Process.sleep(@poll_interval_ms)
          do_reap(running, deadline)
        end

      # Can't tell who is left, so don't escalate against unknown pids.
      {:error, :ps_unavailable} ->
        :unknown
    end
  end

  # SIGKILL takes effect asynchronously; let the caller see the result.
  defp await_killed(members, deadline) do
    liveness = liveness({:ok, members})

    if liveness == :alive and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(@poll_interval_ms)
      await_killed(members, deadline)
    else
      liveness
    end
  end

  # Only for members a listing made just before showed as running.
  defp signal([], _signal), do: :ok

  defp signal(members, signal) do
    # Best-effort: kill(1) exits non-zero when some pids are already gone.
    System.cmd("kill", ["-" <> signal | Enum.map(members, &Integer.to_string(elem(&1, 0)))],
      stderr_to_stdout: true
    )

    :ok
  rescue
    _ -> :ok
  end

  # Lists the selected processes, with start times that a clock step does not
  # change. The selection must include this VM.
  defp ps(selection) do
    case list(selection, @attempts) do
      {:ok, processes} -> {:ok, processes}
      {:error, detail} -> ps_unavailable(detail)
    end
  rescue
    error -> ps_unavailable(Exception.message(error))
  end

  defp list(selection, attempts_left) do
    with {:ok, boot} <- boot(),
         {:ok, processes} <- run_ps(selection),
         {:ok, boot_after} <- boot() do
      cond do
        boot_after == boot -> {:ok, since_boot(processes, boot)}
        attempts_left > 1 -> list(selection, attempts_left - 1)
        true -> {:error, "the system clock changed during every listing"}
      end
    end
  end

  # The boot time that Linux start times are based on, and the boot's id. `nil`
  # on macOS, whose start times do not depend on either.
  defp boot do
    case Application.get_env(:stateagent, :linux_proc_dir, default_proc_dir()) do
      nil ->
        {:ok, nil}

      proc ->
        with {:ok, btime} <- read_proc(proc, "stat", ~r/^btime (\d+)$/m),
             {:ok, boot_id} <- read_proc(proc, "sys/kernel/random/boot_id", ~r/\A(\S+)\s*\z/),
             do: {:ok, {String.to_integer(btime), boot_id}}
    end
  end

  defp default_proc_dir, do: if(:os.type() == {:unix, :linux}, do: "/proc")

  defp read_proc(proc, file, pattern) do
    path = Path.join(proc, file)

    with {:ok, content} <- File.read(path),
         [_, value] <- Regex.run(pattern, content) do
      {:ok, value}
    else
      _missing -> {:error, "#{path} could not be read"}
    end
  end

  defp since_boot(processes, nil), do: processes

  defp since_boot(processes, {btime, boot_id}) do
    Map.new(processes, fn {pid, process} ->
      {:ok, started_at, 0} = DateTime.from_iso8601(process.started_at)
      {pid, %{process | started_at: "#{boot_id}+#{DateTime.to_unix(started_at) - btime}"}}
    end)
  end

  # Without this VM's own pid in the output, ps did not really answer.
  defp run_ps(selection) do
    executable = Application.get_env(:stateagent, :ps_executable, "ps")
    # -ww: without a terminal, macOS cuts lines at 79 columns.
    args = selection ++ ["-ww", "-o", "pid=,ppid=,lstart=,command="]
    # A fixed locale and time zone keep start times comparable across restarts.
    env = [{"LC_ALL", "C"}, {"TZ", "UTC"}]
    {output, status} = System.cmd(executable, args, env: env, stderr_to_stdout: true)
    processes = parse_processes(output)

    if Map.has_key?(processes, String.to_integer(System.pid())),
      do: {:ok, processes},
      else: {:error, "exit status #{status}"}
  end

  defp ps_unavailable(detail) do
    Logger.warning(
      "cannot list OS processes with ps (#{detail}); process trees are left unsignalled"
    )

    {:error, :ps_unavailable}
  end

  defp bfs([], _children, acc), do: acc

  defp bfs([pid | rest], children, acc) do
    if Map.has_key?(acc, pid) do
      bfs(rest, children, acc)
    else
      bfs(rest ++ Map.get(children, pid, []), children, Map.put(acc, pid, true))
    end
  end
end
