defmodule Stateagent.ProcessTreeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Stateagent.Test.OSHelpers

  alias Stateagent.ProcessTree

  describe "parse_processes/1" do
    # Same instants as printed by each system with LC_ALL=C TZ=UTC.
    @macos """
      354     1 Fri Dec  5 09:00:26 2025     /sbin/launchd
    65560   354 Thu Dec 25 23:59:01 2025     node /opt/homebrew/bin/codex exec --json
    """
    @linux """
        354       1 Fri Dec  5 09:00:26 2025 /sbin/launchd
      65560     354 Thu Dec 25 23:59:01 2025 node /opt/homebrew/bin/codex exec --json
    """

    test "reads the same identities from macOS and Linux output" do
      expected = %{
        354 => %{parent: 1, started_at: "2025-12-05T09:00:26Z", command: "/sbin/launchd"},
        65_560 => %{
          parent: 354,
          started_at: "2025-12-25T23:59:01Z",
          command: "node /opt/homebrew/bin/codex exec --json"
        }
      }

      assert ProcessTree.parse_processes(@macos) == expected
      assert ProcessTree.parse_processes(@linux) == expected
    end

    test "keeps a process whose command line is empty" do
      assert %{7 => %{command: ""}} =
               ProcessTree.parse_processes("7 1 Fri Dec  5 09:00:26 2025 \n")
    end

    test "reads command lines with very long runs of spaces" do
      spaces = String.duplicate(" ", 1_000_000)
      line = "7 1 Fri Dec  5 09:00:26 2025"

      for {command, expected} <- [
            {"echo a" <> spaces <> "b", "echo a" <> spaces <> "b"},
            {"echo a" <> spaces, "echo a"},
            {spaces, ""}
          ] do
        assert %{7 => %{command: parsed}} = ProcessTree.parse_processes("#{line} #{command}\n")
        assert parsed == expected
      end
    end

    test "ignores lines that are not processes" do
      assert ProcessTree.parse_processes("ps: Operation not permitted\n\n") == %{}
    end
  end

  describe "list_processes/0" do
    test "a process keeps its start time, also across exec" do
      {port, os_pid} = spawn_bash("sleep 1; exec sleep 500")
      on_exit(fn -> cleanup_tree(os_pid, port) end)

      assert {:ok, %{^os_pid => %{started_at: started_at, command: before}}} =
               ProcessTree.list_processes()

      assert before =~ "bash"
      assert await_command(os_pid, "sleep 500").started_at == started_at
      assert ProcessTree.started_at(os_pid) == started_at
    end

    defp await_command(os_pid, command, attempts \\ 200) do
      assert {:ok, %{^os_pid => process}} = ProcessTree.list_processes()

      if process.command == command do
        process
      else
        assert attempts > 0, "#{os_pid} never became #{command}"

        receive do
        after
          20 -> :ok
        end

        await_command(os_pid, command, attempts - 1)
      end
    end
  end

  describe "identity checks" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      script_ps(dir)
    end

    test "a root that is gone, replaced or was never identified is not signalled", %{tmp_dir: dir} do
      os_pid = start_os_process("exec sleep 40")
      start = scripted_start(2)

      put_processes(dir, [{os_pid, 1, 9, "sleep 40"}])
      replaced = ProcessTree.terminate(os_pid, start)
      assert replaced == {:error, :root_gone}

      put_processes(dir, [])
      assert ProcessTree.terminate(os_pid, start) == {:error, :root_gone}
      assert ProcessTree.terminate(os_pid, nil) == {:error, :unidentified}
      assert ProcessTree.terminate(nil, nil) == {:error, :unidentified}

      # Not found is not the same as dead.
      assert ProcessTree.liveness(replaced) == :unknown
      assert ProcessTree.reap(replaced, 0) == :unknown
      refute ProcessTree.alive?(replaced)
      assert :ok = ProcessTree.kill(replaced)
      assert os_alive?(os_pid)
    end

    test "SIGKILL skips a member whose pid was reused after SIGTERM", %{tmp_dir: dir} do
      for kill <- [&ProcessTree.kill/1, &ProcessTree.reap(&1, 0)] do
        [root, reused] = [start_stubborn_process(dir), start_stubborn_process(dir)]
        put_processes(dir, [{root, 1, 2, "bash"}, {reused, root, 2, "bash"}])

        token = ProcessTree.terminate(root, scripted_start(2))
        assert ProcessTree.liveness(token) == :alive

        put_processes(dir, [{root, 1, 2, "bash"}, {reused, 1, 9, "other"}])
        kill.(token)

        await_os_dead([root])
        assert os_alive?(reused)
      end
    end

    test "an unidentified process that still runs is reported, one that is gone is not", %{
      tmp_dir: dir
    } do
      os_pid = start_os_process("exec sleep 40")
      put_processes(dir, [{os_pid, 1, 2, "sleep 40"}])

      log = capture_log(fn -> ProcessTree.terminate(os_pid, nil) end)
      assert log =~ "process #{os_pid} "
      assert os_alive?(os_pid)

      put_processes(dir, [])

      assert capture_log(fn ->
               ProcessTree.terminate(os_pid, nil)
               ProcessTree.terminate(os_pid, scripted_start(2))
               ProcessTree.terminate(nil, nil)
             end) == ""
    end

    @tag :capture_log
    test "reading a start time survives a failed ps, but gives up in the end", %{tmp_dir: dir} do
      os_pid = start_os_process("exec sleep 40")
      put_processes(dir, [{os_pid, 1, 2, "sleep 40"}])

      during_ps(dir, "rm '#{dir}/on-ps'; exit 1")
      assert ProcessTree.started_at(os_pid) == scripted_start(2)

      during_ps(dir, "echo failed >> '#{dir}/failures'; exit 1")
      assert ProcessTree.started_at(os_pid) == nil
      assert File.read!(Path.join(dir, "failures")) == String.duplicate("failed\n", 3)
    end
  end

  describe "when the system clock is stepped" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      script_ps(dir)
    end

    # Linux derives start times from the boot time, which moves with the clock.
    # macOS stores them, so there the listing stays as it is.
    for system <- [:linux, :macos], step <- [1, 30] do
      @tag system: system, step: step
      test "#{system}: a step of #{step}s before a cancel does not hide the process", %{
        tmp_dir: dir,
        system: system,
        step: step
      } do
        os_pid = start_stubborn_process(dir)
        started_at = listed_start(dir, system, os_pid)

        step_clock(dir, system, step, os_pid)
        token = ProcessTree.terminate(os_pid, started_at)
        assert ProcessTree.liveness(token) == :alive
        assert ProcessTree.reap(token, 0) == :dead
        await_os_dead([os_pid])
      end

      @tag system: system, step: step
      test "#{system}: a step of #{step}s during the grace period is not taken for an exit", %{
        tmp_dir: dir,
        system: system,
        step: step
      } do
        os_pid = start_stubborn_process(dir)
        token = ProcessTree.terminate(os_pid, listed_start(dir, system, os_pid))

        step_clock(dir, system, step, os_pid)
        assert ProcessTree.liveness(token) == :alive
        assert ProcessTree.reap(token, 0) == :dead
        await_os_dead([os_pid])
      end
    end

    test "linux: a later process with the same pid is still told apart", %{tmp_dir: dir} do
      os_pid = start_os_process("exec sleep 40")
      started_at = listed_start(dir, :linux, os_pid)

      # Listed as before, but the boot time says it started a second earlier.
      script_linux_clock(dir, 2)
      assert ProcessTree.terminate(os_pid, started_at) == {:error, :root_gone}

      # The same time since boot, in another boot.
      script_linux_clock(dir, 1, "boot-b")
      assert ProcessTree.terminate(os_pid, started_at) == {:error, :root_gone}
      assert os_alive?(os_pid)
    end

    test "linux: a clock that changes during every listing is an error", %{tmp_dir: dir} do
      os_pid = start_os_process("exec sleep 40")
      started_at = listed_start(dir, :linux, os_pid)
      calls = length(ps_calls(dir))
      during_ps(dir, "echo \"btime $RANDOM$$\" > '#{dir}/proc/stat'")

      log =
        capture_log(fn ->
          assert ProcessTree.terminate(os_pid, started_at) == {:error, :ps_unavailable}
        end)

      assert log =~ "clock"
      assert length(ps_calls(dir)) == calls + 3
      assert os_alive?(os_pid)
    end

    test "linux: without a boot time or boot id nothing is signalled", %{tmp_dir: dir} do
      os_pid = start_os_process("exec sleep 40")
      started_at = listed_start(dir, :linux, os_pid)

      for {file, content} <- [
            {"stat", nil},
            {"stat", "cpu  1 2 3 4\n"},
            {"sys/kernel/random/boot_id", nil},
            {"sys/kernel/random/boot_id", "\n"}
          ] do
        script_linux_clock(dir, 1)
        path = Path.join([dir, "proc", file])
        if content, do: File.write!(path, content), else: File.rm!(path)

        log =
          capture_log(fn ->
            assert ProcessTree.terminate(os_pid, started_at) == {:error, :ps_unavailable}
          end)

        assert log =~ Path.basename(file)
        assert os_alive?(os_pid)
      end
    end

    # Lists `os_pid` as started at second 2 and returns the start time read back.
    defp listed_start(dir, system, os_pid) do
      if system == :linux, do: script_linux_clock(dir, 1)
      put_processes(dir, [{os_pid, 1, 2, "bash"}])
      started_at = ProcessTree.started_at(os_pid)
      assert is_binary(started_at)
      started_at
    end

    defp step_clock(dir, :linux, step, os_pid),
      do: step_clock_during_ps(dir, 1 + step, [{os_pid, 1, 2 + step, "bash"}])

    defp step_clock(_dir, :macos, _step, _os_pid), do: :ok
  end

  describe "when ps cannot run" do
    @describetag :capture_log

    test "a refused or missing ps is an error, never an empty answer" do
      for executable <- ["false", "no-such-ps"] do
        break_ps()
        Application.put_env(:stateagent, :ps_executable, executable)

        assert {:error, :ps_unavailable} = ProcessTree.list_processes()
        token = ProcessTree.terminate(4_000_000, scripted_start(2))
        assert token == {:error, :ps_unavailable}
        assert ProcessTree.liveness(token) == :unknown
        assert ProcessTree.started_at(4_000_000) == nil
      end
    end
  end

  describe "terminate/2 + reap/2" do
    @tag :tmp_dir
    test "SIGTERM kills root, children and grandchildren within the grace window", %{
      tmp_dir: tmp_dir
    } do
      pid_file = Path.join(tmp_dir, "grandchild.pid")

      # bash (root) → sh (child) → sleep (grandchild, pid captured to file)
      command = "sh -c 'sleep 500 & echo $! > \"#{pid_file}\"; wait' & wait"
      {port, os_pid} = spawn_bash(command)
      on_exit(fn -> cleanup_tree(os_pid, port) end)

      grandchild = await_pid_file(pid_file)
      kill_on_exit(grandchild)
      token = ProcessTree.terminate(os_pid, ProcessTree.started_at(os_pid))

      assert ProcessTree.reap(token, 2_000) == :dead
      refute ProcessTree.alive?(token)
      await_os_dead([os_pid, grandchild])
    end

    @tag :tmp_dir
    test "escalates to SIGKILL after the grace window when SIGTERM is ignored", %{
      tmp_dir: tmp_dir
    } do
      pid_file = Path.join(tmp_dir, "child.pid")

      # trap '' TERM before forking: bash AND sleep inherit SIG_IGN for TERM.
      {port, os_pid} = spawn_bash("trap '' TERM; sleep 500 & echo $! > \"#{pid_file}\"; wait")
      on_exit(fn -> cleanup_tree(os_pid, port) end)

      child = await_pid_file(pid_file)
      kill_on_exit(child)
      token = ProcessTree.terminate(os_pid, ProcessTree.started_at(os_pid))

      # TERM is ignored: the tree is still fully alive right after signaling.
      assert ProcessTree.alive?(token)

      assert ProcessTree.reap(token, 100) == :dead
      await_os_dead([os_pid, child])
    end
  end

  describe "signaling dead targets" do
    test "is a no-op that never raises" do
      {port, os_pid} = spawn_bash("sleep 0.2")
      started_at = ProcessTree.started_at(os_pid)
      assert_receive {^port, {:exit_status, 0}}, 5_000

      token = ProcessTree.terminate(os_pid, started_at)
      assert {:error, _reason} = token
      refute ProcessTree.alive?(token)
      refute ProcessTree.alive?(nil)
      assert :ok = ProcessTree.kill(token)
      assert :ok = ProcessTree.kill(nil)
    end
  end

  defp spawn_bash(command) do
    bash = System.find_executable("bash")

    port =
      Port.open({:spawn_executable, bash}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        args: ["-c", command]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  defp cleanup_tree(os_pid, port) do
    kill_tree(os_pid)
    if Port.info(port), do: Port.close(port)
  end
end
