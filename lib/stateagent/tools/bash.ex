defmodule Stateagent.Tools.Bash do
  @moduledoc """
  Runs a shell command with bash and returns exit code plus combined output.

  Requires operator approval (`requires_approval?/0`), so calls to this tool
  pass through the permission gate.

  ## OS process lifetime: a Port, not System.cmd

  The command runs under a `Port` (`Port.open({:spawn_executable, ...})`)
  instead of `System.cmd/3` for one reason: the port reports the shell's OS
  pid (`Port.info(port, :os_pid)`), which `System.cmd/3` never exposes.
  Knowing that pid is the prerequisite for killing the shell AND the process
  tree it forks — `Task.shutdown(:brutal_kill)` only reaches BEAM processes,
  and an Erlang port neither kills nor signals its OS child on
  `Port.close/1` or owner death (verified empirically), so without explicit
  signaling a timed-out or cancelled command keeps running, all the way up
  to the shell itself.

  There is no process-group kill here: the textbook approach — `setsid` the
  shell into its own group and signal the negative pgid — is unavailable
  because macOS ships no `setsid(1)` binary and `Port.open/2` has no
  `setsid`/`setpgid` option. Instead `Stateagent.ProcessTree` snapshots the
  tree from the shell's pid via `ps` and signals it in bulk: SIGTERM first,
  SIGKILL after a bounded grace. A child spawned between snapshot and
  signaling can slip through — the race window is inherent to walk-and-kill
  and probably milliseconds long.

  ## The two kill paths

    * **Tool timeout** — the command runs in the calling process' mailbox
      loop (`drain/4`) with a deadline (context `:timeout`, default
      30s). On timeout the tree is SIGTERM'd, the port closed,
      and `Stateagent.ProcessTree.reap/2` waits up to `:cancel_grace_ms`
      (default 2s) before SIGKILLing survivors. The tool
      then returns its timeout error to the model. If the shell had already
      exited and left background processes holding its output open, those
      cannot be found any more (see `Stateagent.ProcessTree`): they keep
      running, and the error says so.

    * **Session cancel** — while the command runs, the tool registers a
      `Stateagent.Cancel.Handle` under the context's `:session_id`
      (immediately after the spawn; unregistered in an `after`, so only a
      brutal kill of the tool task itself leaves cleanup to the registry's
      owner monitoring). `Stateagent.Agent.Session.cancel/1` signals that
      handle before brutal-killing the turn task and reaps it afterwards.
      Without a `:session_id` in the context (direct `Stateagent.Tools.run/3`
      calls) nothing registers and only the timeout path protects the run.

  A command that races to completion can exit before the tool reads the
  shell's pid off the port; then there is no pid to track and no handle
  registers — a short window in which children of an instant-exiting
  command could slip through, same class of race as the snapshot window
  above.
  """

  @behaviour Stateagent.Tool

  alias Stateagent.Cancel
  alias Stateagent.ProcessTree

  @timeout_ms 30_000
  @cancel_grace_ms 2_000
  @max_output_bytes 100_000

  @impl true
  def name, do: "bash"

  @impl true
  def description do
    "Run a shell command with bash and return its exit code plus combined " <>
      "stdout and stderr. Commands are killed after #{@timeout_ms}ms. " <>
      "Output past the first #{@max_output_bytes} bytes is dropped."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "command" => %{
          "type" => "string",
          "description" => "The shell command to run"
        }
      },
      "required" => ["command"]
    }
  end

  @impl true
  def requires_approval?, do: true

  @impl true
  def run(%{"command" => command}, context) do
    timeout = Keyword.get(context, :timeout, @timeout_ms)
    grace = Keyword.get(context, :cancel_grace_ms, @cancel_grace_ms)
    session_id = Keyword.get(context, :session_id)
    workspace = Keyword.fetch!(context, :workspace)

    case spawn_shell(command, workspace.path) do
      {:ok, port, os_pid} ->
        run_port(port, os_pid, command, session_id, timeout, grace)

      {:error, reason} ->
        {:error, "could not start bash in #{workspace.path}: #{inspect(reason)}"}
    end
  end

  def run(_input, _context) do
    {:error, "invalid input for tool bash: required field missing"}
  end

  defp run_port(port, os_pid, command, session_id, timeout, grace) do
    started_at =
      if session_id && os_pid,
        do: Cancel.register_tree(session_id, "bash: #{command}", os_pid),
        else: ProcessTree.started_at(os_pid)

    try do
      case drain(port, System.monotonic_time(:millisecond) + timeout, [], 0) do
        {:done, output, exit_code} ->
          {:ok, "exit code: #{exit_code}\n#{output}"}

        :timeout ->
          # Signalled while the root lives, before closing the port: a noisy
          # root dies of the closed pipe and orphans its children.
          token = ProcessTree.terminate(os_pid, started_at)
          close_port(port)
          flush_port(port)
          stopped? = ProcessTree.reap(token, grace) == :dead
          {:error, "command timed out after #{timeout}ms#{leftovers(stopped?)}: #{command}"}
      end
    after
      if session_id && os_pid, do: Cancel.unregister(session_id)
    end
  end

  defp leftovers(true), do: ""
  defp leftovers(false), do: " (processes it started may still be running)"

  defp spawn_shell(command, cwd) do
    bash = System.find_executable("bash") || "/bin/bash"

    if File.dir?(cwd), do: open_shell(bash, command, cwd), else: {:error, :enoent}
  end

  defp open_shell(bash, command, cwd) do
    port =
      Port.open({:spawn_executable, bash}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        cd: cwd,
        args: ["-c", command]
      ])

    # A command that exits before we can ask (e.g. a bare `echo hi` under
    # load) leaves the port already gone: no pid to track, nothing to kill.
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    {:ok, port, os_pid}
  rescue
    error in [ArgumentError, ErlangError] -> {:error, error}
  end

  # The deadline is checked before every receive: `after 0` still takes a
  # message that is already queued, so it never fires under steady output.
  # Output past the limit is counted, not kept.
  defp drain(port, deadline, buffer, size) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      :timeout
    else
      receive do
        {^port, {:data, data}} ->
          room = max(@max_output_bytes - size, 0)
          kept = binary_part(data, 0, min(byte_size(data), room))
          # A copy, so a small slice does not keep the whole chunk alive.
          kept = if byte_size(kept) < byte_size(data), do: :binary.copy(kept), else: kept
          drain(port, deadline, [buffer, kept], size + byte_size(data))

        {^port, {:exit_status, exit_code}} ->
          {:done, output(buffer, size), exit_code}
      after
        remaining -> :timeout
      end
    end
  end

  defp output(buffer, size) when size > @max_output_bytes do
    IO.iodata_to_binary([
      buffer,
      "\n\n[truncated: showing first #{@max_output_bytes} of #{size} bytes]"
    ])
  end

  defp output(buffer, _size), do: IO.iodata_to_binary(buffer)

  defp flush_port(port) do
    receive do
      {^port, _message} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  # The command can race to completion between drain's timeout and this
  # close; the emulator already closed the port, which is fine.
  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end
end
