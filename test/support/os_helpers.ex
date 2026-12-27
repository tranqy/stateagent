defmodule Stateagent.Test.OSHelpers do
  @moduledoc """
  Deterministic waits for OS-level state in tests (no `Process.sleep/1`):
  bounded poll loops with `receive after`, the same pattern the session
  tests use for `await_idle/2`.
  """

  import ExUnit.Assertions

  alias Stateagent.ProcessTree

  @doc """
  Waits until `path` exists and holds an OS pid; returns the pid.
  """
  def await_pid_file(path, attempts \\ 1000) do
    # The shell creates the file before it writes the pid.
    with {:ok, content} <- File.read(path), {pid, "\n"} <- Integer.parse(content) do
      pid
    else
      _not_yet ->
        assert attempts > 0, "pid file #{path} never appeared"

        receive do
        after
          5 -> :ok
        end

        await_pid_file(path, attempts - 1)
    end
  end

  @doc """
  Makes every `ps` call fail until the test ends, the way a refused exec
  does: no output, exit status 1. For `async: false` tests only.
  """
  def break_ps do
    Application.put_env(:stateagent, :ps_executable, "false")
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:stateagent, :ps_executable) end)
  end

  @doc """
  Replaces `ps` until the test ends with a script that prints the processes
  given to `put_processes/2` which are still running. The processes and the
  signals they get are real; which pid is whose child, and when each started,
  is up to the test. Start times are taken as macOS prints them, whatever the
  tests run on; see `script_linux_clock/2`. For `async: false` tests only.
  """
  def script_ps(dir) do
    script = Path.join(dir, "scripted-ps")

    File.write!(script, """
    #!/bin/bash
    only=
    [ "$1" = -p ] && only=",$2,"
    while [ -e "#{dir}/hold" ]; do sleep 0.01; done
    [ -e "#{dir}/on-ps" ] && . "#{dir}/on-ps"
    while read -r keep pid ppid rest; do
      [ -n "$only" ] && [[ "$only" != *",$pid,"* ]] && continue
      [ "$keep" = 1 ] || kill -0 "$pid" 2>/dev/null || continue
      case "$*" in
        *ppid=*lstart=*) echo "$pid $ppid $rest" ;;
        *lstart=*) echo "$pid $rest" ;;
        *ppid=*) echo "$pid $ppid" ;;
        *) echo "$pid" ;;
      esac
    done < "#{dir}/processes"
    echo "$*" >> "#{dir}/ps-calls"
    """)

    File.chmod!(script, 0o755)
    put_processes(dir, [])
    Application.put_env(:stateagent, :ps_executable, script)
    Application.put_env(:stateagent, :linux_proc_dir, nil)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:stateagent, :ps_executable)
      Application.delete_env(:stateagent, :linux_proc_dir)
    end)
  end

  @doc """
  Makes the scripted `ps` count as a Linux one, on a system that booted at
  `boot_second` of the minute of `scripted_start/1`. Call it after `script_ps/1`.
  """
  def script_linux_clock(dir, boot_second, boot_id \\ "boot-a") do
    proc = Path.join(dir, "proc")
    File.mkdir_p!(Path.join(proc, "sys/kernel/random"))
    File.write!(Path.join(proc, "sys/kernel/random/boot_id"), boot_id <> "\n")
    File.write!(Path.join(proc, "stat"), proc_stat(boot_second))
    Application.put_env(:stateagent, :linux_proc_dir, proc)
  end

  @doc """
  Steps the scripted Linux clock during the next `ps` call: from then on the
  boot time is `boot_second` and `processes` are listed.
  """
  def step_clock_during_ps(dir, boot_second, processes) do
    File.write!(Path.join(dir, "next-stat"), proc_stat(boot_second))
    File.write!(Path.join(dir, "next-processes"), process_lines(processes))

    during_ps(dir, """
    mv -f '#{dir}/next-stat' '#{dir}/proc/stat'
    mv -f '#{dir}/next-processes' '#{dir}/processes'
    rm '#{dir}/on-ps'
    """)
  end

  @doc "Runs `commands` at the start of every scripted `ps` call."
  def during_ps(dir, commands) do
    path = Path.join(dir, "on-ps")
    File.write!(path <> ".new", commands)
    File.rename!(path <> ".new", path)
  end

  defp proc_stat(boot_second) do
    {:ok, boot, 0} = DateTime.from_iso8601(scripted_start(boot_second))
    "cpu  1 2 3 4\nctxt 5\nbtime #{DateTime.to_unix(boot)}\nprocesses 6\n"
  end

  @doc """
  Makes the scripted `ps` wait until the next `put_processes/2`: for code that
  looks a process up before the test can know its pid.
  """
  def hold_ps(dir), do: File.touch!(Path.join(dir, "hold"))

  @doc "The arguments of every finished call to the scripted `ps`, in order."
  def ps_calls(dir) do
    case File.read(Path.join(dir, "ps-calls")) do
      {:ok, calls} -> String.split(calls, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc "Waits until `check` returns something other than `nil` or `false`; returns it."
  def await(what, check, attempts \\ 1000) do
    if result = check.() do
      result
    else
      assert attempts > 0, "never happened: #{what}"

      receive do
      after
        5 -> :ok
      end

      await(what, check, attempts - 1)
    end
  end

  @doc """
  A shell command that starts `sleep 40` in the background and then exits once
  `release/1` is called, leaving the child holding its output open.
  """
  def background_child_command(dir) do
    """
    sleep 40 & echo $! > '#{dir}/child'; echo $$ > '#{dir}/root'
    while [ ! -e '#{dir}/go' ]; do sleep 0.02; done
    """
  end

  @doc "The `{root, child}` pids of a running `background_child_command/1`, once listed."
  def await_background_child(dir) do
    root = await_pid_file(Path.join(dir, "root"))
    child = await_pid_file(Path.join(dir, "child"))
    kill_on_exit(child)
    put_processes(dir, [{root, 1, 2, "bash"}, {child, root, 2, "sleep 40"}])
    {root, child}
  end

  @doc "Lets the shell of a `background_child_command/1` exit; its pid is free on return."
  def exit_root(dir, root) do
    File.touch!(Path.join(dir, "go"))
    await_os_dead([root])
  end

  @doc """
  Lets a `background_child_command/1` shell exit and lists its pid as another
  process with a child of its own. Returns that child, which must survive.
  """
  def reuse_root_pid(dir) do
    {root, _child} = await_background_child(dir)
    # The start time must have been read before the pid changes hands.
    await("a finished listing", fn -> ps_calls(dir) != [] end)
    exit_root(dir, root)
    stranger = start_os_process("exec sleep 40")
    put_processes(dir, [{root, 1, 9, "other", :always}, {stranger, root, 9, "sleep 40"}])
    stranger
  end

  @doc """
  Sets what the scripted `ps` lists: `{pid, parent_pid, start_second, command}`,
  all started in the minute of `scripted_start/1`. A fifth element `:always`
  lists a pid even when no such process runs. This VM is always listed.
  """
  def put_processes(dir, processes) do
    # Renamed into place, so a running script never reads half a table.
    path = Path.join(dir, "processes")
    File.write!(path <> ".new", process_lines(processes))
    File.rename!(path <> ".new", path)
    File.rm(Path.join(dir, "hold"))
    :ok
  end

  defp process_lines(processes) do
    for process <- [{System.pid(), 1, 0, "beam", :always} | processes] do
      {pid, parent, second, command, keep} =
        case process do
          {pid, parent, second, command} -> {pid, parent, second, command, 0}
          {pid, parent, second, command, :always} -> {pid, parent, second, command, 1}
        end

      "#{keep} #{pid} #{parent} Thu Dec 25 09:00:#{two_digits(second)} 2025 #{command}\n"
    end
  end

  @doc "The start time the scripted `ps` reports for `start_second`."
  def scripted_start(second), do: "2025-12-25T09:00:#{two_digits(second)}Z"

  defp two_digits(second), do: second |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc "Starts a process that ignores SIGTERM and is ready to be signalled; returns its pid."
  def start_stubborn_process(dir) do
    ready = Path.join(dir, "ready-#{System.unique_integer([:positive])}")

    os_pid =
      start_os_process("trap '' TERM; echo $$ > '#{ready}'; while :; do sleep 0.1; done")

    ^os_pid = await_pid_file(ready)
    os_pid
  end

  @doc "Starts a real OS process that is killed when the test ends; returns its pid."
  def start_os_process(command) do
    bash = System.find_executable("bash")

    port =
      Port.open({:spawn_executable, bash}, [:binary, :exit_status, :hide, args: ["-c", command]])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    kill_on_exit(os_pid)
    os_pid
  end

  @doc "Kills `os_pid` when the test ends, without needing `ps`."
  def kill_on_exit(os_pid) do
    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", "#{os_pid}"], stderr_to_stdout: true)
    end)
  end

  @doc "Kills the process tree of `os_pid`, or only the process itself when `ps` cannot run."
  def kill_tree(os_pid) do
    os_pid |> ProcessTree.terminate(ProcessTree.started_at(os_pid)) |> ProcessTree.kill()
    System.cmd("kill", ["-KILL", "#{os_pid}"], stderr_to_stdout: true)
    :ok
  end

  @doc "Whether an OS process with this pid exists, checked without `ps`."
  def os_alive?(os_pid) do
    match?({_, 0}, System.cmd("kill", ["-0", "#{os_pid}"], stderr_to_stdout: true))
  end

  @doc """
  Waits until none of the OS pids in `pids` are alive anymore.
  """
  def await_os_dead(pids, attempts \\ 250) do
    if Enum.any?(pids, &os_alive?/1) do
      assert attempts > 0, "OS processes #{inspect(pids)} survived"

      receive do
      after
        20 -> :ok
      end

      await_os_dead(pids, attempts - 1)
    else
      :ok
    end
  end
end
