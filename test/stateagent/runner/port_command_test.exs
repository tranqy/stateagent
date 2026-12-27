defmodule Stateagent.Runner.PortCommandTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Cancel
  alias Stateagent.Cancel.Handle
  alias Stateagent.Events
  alias Stateagent.Runner.PortCommand

  import Stateagent.Test.OSHelpers

  setup do
    session_id = "port-#{System.unique_integer([:positive])}"
    {:ok, session_id: session_id}
  end

  test "closes stdin when the command requests null input" do
    session_id = "port-null-#{System.unique_integer([:positive])}"

    spec = %{
      executable: "sh",
      args: ["-c", "if read line; then echo unexpected:$line; else echo eof; fi"],
      session_id: session_id,
      stdin: :null
    }

    assert {:ok, 0} = PortCommand.run(spec, &send(self(), {:line, &1}))
    assert_received {:line, "eof\n"}
  end

  test "defaults stdin to null for specs without a stdin key", %{session_id: session_id} do
    spec = %{
      executable: "sh",
      args: ["-c", "if read line; then echo unexpected:$line; else echo eof; fi"],
      session_id: session_id
    }

    assert {:ok, 0} = PortCommand.run(spec, &send(self(), {:line, &1}))
    assert_received {:line, "eof\n"}
  end

  test "records the spawn and its terminal state on the event spine", %{session_id: session_id} do
    spec = %{
      executable: "sh",
      args: ["-c", "echo done"],
      session_id: session_id,
      causation_id: "causal-parent"
    }

    assert {:ok, 0} = PortCommand.run(spec, fn _line -> :ok end)

    events = Events.list_session(session_id)
    types = Enum.map(events, & &1.type)
    assert types == ["os.spawned", "os.reaped"]

    spawned = hd(events)
    assert is_integer(spawned.payload["os_pid"])
    assert spawned.payload["executable"] == "sh"
    assert spawned.causation_id == "causal-parent"

    reaped = List.last(events)
    assert reaped.payload["outcome"] == "exited"
    assert reaped.payload["exit_status"] == 0
    assert reaped.payload["os_pid"] == spawned.payload["os_pid"]
    assert reaped.payload["spawn_event_id"] == spawned.event_id
  end

  test "records when the process started, so its pid can be told from a reused one", %{
    session_id: session_id
  } do
    spec = %{executable: "sh", args: ["-c", "sleep 1"], session_id: session_id}

    assert {:ok, 0} = PortCommand.run(spec, fn _line -> :ok end)
    assert [%{payload: %{"started_at" => started_at}} | _] = Events.list_session(session_id)
    # A UTC time on macOS; the boot id and seconds since boot on Linux.
    assert started_at =~ ~r/\A(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ|[0-9a-f-]{36}\+\d+)\z/
  end

  test "the deadline holds against a command that never stops writing lines", %{
    session_id: session_id
  } do
    spec = %{executable: "yes", args: [], session_id: session_id, turn_deadline_ms: 200}
    # Slower than the command, so there is always another line queued.
    slow = fn _line -> Enum.each(1..2_000, &:erlang.phash2/1) end

    task =
      Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
        PortCommand.run(spec, slow)
      end)

    assert {:ok, {:error, :deadline_exceeded}} =
             Task.yield(task, 20_000) || Task.shutdown(task, :brutal_kill)
  end

  test "a raising line callback still closes the spawn record", %{session_id: session_id} do
    spec = %{executable: "sh", args: ["-c", "echo hi; sleep 30"], session_id: session_id}

    assert {:error, {:command_failed, "boom"}} = PortCommand.run(spec, fn _ -> raise "boom" end)

    assert [%{type: "os.spawned"} = spawned, %{type: "os.reaped", payload: payload}] =
             Events.list_session(session_id)

    assert payload["outcome"] == "command_failed"
    assert payload["spawn_event_id"] == spawned.event_id
  end

  @tag :capture_log
  test "a tree that could not be checked is not recorded as reaped", %{session_id: session_id} do
    break_ps()

    spec = %{
      executable: "sh",
      args: ["-c", "sleep 2"],
      session_id: session_id,
      turn_deadline_ms: 100
    }

    assert {:error, :deadline_exceeded} = PortCommand.run(spec, fn _line -> :ok end)
    assert [%{type: "os.spawned", payload: payload}] = Events.list_session(session_id)
    assert payload["started_at"] == nil
  end

  @tag :capture_log
  test "the turn deadline unblocks the runner and terminates the child tree", %{
    session_id: session_id
  } do
    spec = %{
      executable: "sh",
      args: ["-c", "sleep 30"],
      session_id: session_id,
      turn_deadline_ms: 200
    }

    assert {:error, :deadline_exceeded} =
             run_with_timeout(spec, 5_000)

    assert [%{type: "os.spawned"} = spawned, %{type: "os.reaped"} = reaped] =
             Events.list_session(session_id)

    os_pid = spawned.payload["os_pid"]
    assert reaped.payload["outcome"] == "deadline_exceeded"

    # The parked CLI tree must not survive the deadline.
    await_os_dead([os_pid])
  end

  @tag :tmp_dir
  test "a run cut short after the command already exited closes the record", %{
    session_id: session_id,
    tmp_dir: dir
  } do
    script_ps(dir)
    test_pid = self()
    spec = %{executable: "sh", args: ["-c", "echo $$"], session_id: session_id}

    # Raises only once the exit status is in the mailbox behind the line.
    raise_after_exit = fn _line ->
      await("the exit status", fn ->
        {:messages, messages} = Process.info(self(), :messages)
        Enum.any?(messages, &match?({_port, {:exit_status, 0}}, &1))
      end)

      send(test_pid, :exited)
      raise "boom"
    end

    assert {:error, {:command_failed, "boom"}} = PortCommand.run(spec, raise_after_exit)
    assert_received :exited

    assert [%{type: "os.spawned"}, %{type: "os.reaped", payload: payload}] =
             Events.list_session(session_id)

    assert payload["outcome"] == "command_failed"
  end

  test "caps the pending noeol buffer", %{session_id: session_id} do
    spec = %{
      executable: "sh",
      args: ["-c", "head -c 9000000 /dev/zero | tr '\\0' a; sleep 30"],
      session_id: session_id
    }

    assert {:error, {:line_limit_exceeded, maximum}} = run_with_timeout(spec, 10_000)
    assert maximum == 4 * 1024 * 1024

    assert [%{type: "os.spawned"}, %{type: "os.reaped", payload: payload}] =
             Events.list_session(session_id)

    assert payload["outcome"] == "line_limit_exceeded"
  end

  @tag :capture_log
  test "a nonzero exit status surfaces with the trailing partial line flushed", %{
    session_id: session_id
  } do
    # The sleep keeps the child alive until the port owner has consumed the
    # noeol tail: a child that exits immediately can race the delivery of
    # its last partial chunk against exit_status.
    spec = %{
      executable: "sh",
      args: ["-c", "printf 'complete line\\nno trailing newline'; sleep 0.2; exit 7"],
      session_id: session_id
    }

    assert {:ok, 7} = PortCommand.run(spec, &send(self(), {:line, &1}))
    assert_received {:line, "complete line\n"}

    assert [%{type: "os.spawned"}, %{type: "os.reaped", payload: payload}] =
             Events.list_session(session_id)

    assert payload["outcome"] == "exited"
    assert payload["exit_status"] == 7
  end

  test "stderr lines are captured on the combined stream", %{session_id: session_id} do
    spec = %{
      executable: "sh",
      args: ["-c", "echo out; echo err >&2"],
      session_id: session_id
    }

    assert {:ok, 0} = PortCommand.run(spec, &send(self(), {:line, &1}))

    assert_received {:line, "out\n"}
    assert_received {:line, "err\n"}
  end

  @tag :capture_log
  test "a spawn failure becomes a tagged error and never registers or announces the child", %{
    session_id: session_id
  } do
    # A malformed `:env` term makes Port.open raise :badarg — the same class
    # of malformed-spec failure as an unexecutable child. (Note: Port.open
    # requires charlist name/value pairs, so even binary-string env values
    # land here; no current runner spec passes `:env`.)
    spec = %{
      executable: "sh",
      args: ["-c", "echo hi"],
      session_id: session_id,
      env: %{"FOO" => "bar"}
    }

    assert {:error, {:spawn_failed, message}} = PortCommand.run(spec, fn _line -> :ok end)
    assert is_binary(message)
    assert message != ""

    assert Events.list_session(session_id) == []
    assert Cancel.lookup(session_id) == []
  end

  # The registration race: the child can outlive the port record by only a
  # few instructions, so hammer a fast-exiting child and require every run
  # to return cleanly with a complete event pair and an unregistered handle.
  test "a fast-exiting child never wedges registration or cleanup", %{session_id: base_id} do
    for n <- 1..25 do
      session_id = "#{base_id}-#{n}"

      spec = %{
        executable: "sh",
        args: ["-c", "true"],
        session_id: session_id
      }

      assert {:ok, 0} = PortCommand.run(spec, fn _line -> flunk("no lines expected") end)

      assert [%{type: "os.spawned", payload: spawned}, %{type: "os.reaped", payload: reaped}] =
               Events.list_session(session_id)

      assert reaped["os_pid"] == spawned["os_pid"]
      assert reaped["outcome"] == "exited"
      assert Cancel.lookup(session_id) == []
    end
  end

  # The documented cancel sequence (Stateagent.Cancel moduledoc): graceful
  # stop_session signals the registered tree, the turn task is brutally
  # killed, and reap bounds the wait for survivors. The port owner may die
  # mid-receive, so the guarantee that matters is OS-level: nothing survives.
  @tag :capture_log
  test "mid-stream Cancel.stop_session terminates the whole child tree", %{session_id: session_id} do
    test_pid = self()
    pid_dir = Path.join(System.tmp_dir!(), "port-cancel-#{System.unique_integer([:positive])}")
    File.mkdir_p!(pid_dir)

    script = """
    echo $$ > "#{pid_dir}/root.pid"
    sleep 300 &
    echo $! > "#{pid_dir}/child.pid"
    echo ready
    while true; do echo tick; sleep 0.05; done
    """

    spec = %{
      executable: "sh",
      args: ["-c", script],
      session_id: session_id
    }

    task =
      Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
        # The callback runs in the task process; route lines to this test.
        PortCommand.run(spec, fn line -> send(test_pid, {:line, line}) end)
      end)

    task_ref = Process.monitor(task.pid)

    assert_receive {:line, "ready\n"}, 5_000
    root_pid = await_pid_file(Path.join(pid_dir, "root.pid"))
    child_pid = await_pid_file(Path.join(pid_dir, "child.pid"))
    assert os_alive?(root_pid)
    assert os_alive?(child_pid)

    assert [{%Handle{}, _token}] = tokens = Cancel.stop_session(session_id)

    Task.shutdown(task, :brutal_kill)
    Cancel.reap(tokens, 5_000)

    assert_receive {:DOWN, ^task_ref, :process, _pid, _reason}, 5_000

    await_os_dead([root_pid, child_pid])

    File.rm_rf!(pid_dir)
  end

  describe "a command whose shell exits before its background child" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      script_ps(dir)
    end

    test "is not recorded as reaped at the deadline", %{session_id: session_id, tmp_dir: dir} do
      {task, root, child} = run_with_background_child(session_id, dir, %{turn_deadline_ms: 1_500})
      put_processes(dir, [{child, 1, 2, "sleep 40"}])

      assert {:error, :deadline_exceeded} = Task.await(task, 10_000)
      assert [%{type: "os.spawned", payload: payload}] = Events.list_session(session_id)
      assert payload["os_pid"] == root
      assert payload["started_at"] == scripted_start(2)
      # Stopping it is a known limit; the point is that the record stays open.
      assert os_alive?(child)
    end

    test "is not signalled through a pid that now belongs to someone else", %{
      session_id: session_id,
      tmp_dir: dir
    } do
      {task, _root, _child} = run_with_background_child(session_id, dir, %{})
      stranger = reuse_root_pid(dir)

      assert [_] = tokens = Cancel.stop_session(session_id)
      Task.shutdown(task, :brutal_kill)
      Cancel.reap(tokens, 100)

      assert os_alive?(stranger)
    end

    defp run_with_background_child(session_id, dir, opts) do
      hold_ps(dir)
      args = ["-c", background_child_command(dir)]
      spec = Map.merge(%{executable: "bash", args: args, session_id: session_id}, opts)

      task =
        Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
          PortCommand.run(spec, fn _line -> :ok end)
        end)

      {root, child} = await_background_child(dir)
      await("the spawn record", fn -> Events.list_session(session_id) != [] end)
      exit_root(dir, root)
      {task, root, child}
    end
  end

  # PortCommand.run/2 blocks on receive; run it in a supervised task and
  # assert on the DOWN message so a regression that hangs forever fails the
  # test instead of hanging the suite.
  defp run_with_timeout(spec, timeout) do
    task =
      Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
        PortCommand.run(spec, fn _line -> :ok end)
      end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        flunk("PortCommand.run/2 did not return within #{timeout}ms")
    end
  end
end
