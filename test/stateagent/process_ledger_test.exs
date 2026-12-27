defmodule Stateagent.ProcessLedgerTest do
  use Stateagent.DataCase, async: false

  import ExUnit.CaptureLog
  import Stateagent.Test.OSHelpers

  alias Stateagent.Cancel
  alias Stateagent.Events
  alias Stateagent.ProcessLedger
  alias Stateagent.ProcessTree

  setup do
    session_id = "ledger-#{System.unique_integer([:positive])}"
    {:ok, session_id: session_id}
  end

  test "reap_session terminates a recorded tree that outlived its owner", %{
    session_id: session_id
  } do
    {port, os_pid} = spawn_sleeper()

    on_exit(fn ->
      kill_tree(os_pid)

      if Port.info(port), do: Port.close(port)
    end)

    record_spawn(session_id, os_pid, "sleep")

    assert os_alive?(os_pid)

    reaped = ProcessLedger.reap_session(session_id, 2_000, reason: :task_crash)

    assert [%{os_pid: ^os_pid, executable: "sleep"}] = reaped
    await_os_dead([os_pid])

    assert [os_reaped] = reaped_events(session_id)
    assert os_reaped.payload["reason"] == "task_crash"
    assert os_reaped.payload["outcome"] == "terminated"
    assert os_reaped.payload["os_pid"] == os_pid
  end

  test "reap_session never kills a pid whose process does not match the record", %{
    session_id: session_id
  } do
    {port, os_pid} = spawn_sleeper()

    on_exit(fn ->
      kill_tree(os_pid)

      if Port.info(port), do: Port.close(port)
    end)

    record_spawn(session_id, os_pid, "totally-not-this-command")

    assert [] = ProcessLedger.reap_session(session_id, 2_000)
    assert os_alive?(os_pid)
  end

  test "spawns already reaped, reused pids and records without a start time are left alone", %{
    session_id: session_id
  } do
    {port, os_pid} = spawn_sleeper()

    on_exit(fn ->
      kill_tree(os_pid)

      if Port.info(port), do: Port.close(port)
    end)

    # Legacy record.
    emit_spawn(session_id, %{"os_pid" => os_pid, "executable" => "sleep"})

    # The pid belonged to an earlier process.
    emit_spawn(session_id, %{
      "os_pid" => os_pid,
      "executable" => "sleep",
      "started_at" => "2001-01-01T00:00:00Z"
    })

    # Closed record.
    closed = record_spawn(session_id, os_pid, "sleep")

    {:ok, _} =
      Events.emit(session_id, "os.reaped", %{
        "os_pid" => os_pid,
        "outcome" => "exited",
        "spawn_event_id" => closed.event_id
      })

    assert [] = ProcessLedger.reap_session(session_id, 2_000)
    assert os_alive?(os_pid)
  end

  test "without a working ps nothing is signalled or recorded, and the log says so", %{
    session_id: session_id
  } do
    {port, os_pid} = spawn_sleeper()
    kill_on_exit(os_pid)

    emit_spawn(session_id, %{
      "os_pid" => os_pid,
      "executable" => "sleep",
      "started_at" => "2025-12-25T09:00:26Z"
    })

    break_ps()

    log =
      capture_log(fn -> assert [] = ProcessLedger.reap_session(session_id, 100) end)

    assert log =~ "could not be checked"
    assert reaped_events(session_id) == []
    assert os_alive?(os_pid)
    assert Port.info(port)
  end

  describe "same_process?/2" do
    @record %{executable: "codex", started_at: "2025-12-25T09:00:26Z"}

    test "needs the same start time and the executable as a whole word" do
      for command <- ["codex exec", "/usr/local/bin/codex exec", "node /opt/bin/codex exec"] do
        assert ProcessLedger.same_process?(@record, process(command))
      end

      refute ProcessLedger.same_process?(@record, nil)
      refute ProcessLedger.same_process?(@record, process("vim codex.md"))
      refute ProcessLedger.same_process?(@record, process("codex-helper"))

      refute ProcessLedger.same_process?(@record, %{
               process("codex exec")
               | started_at: "2025-12-25T09:00:27Z"
             })
    end

    defp process(command), do: %{started_at: "2025-12-25T09:00:26Z", command: command}
  end

  test "reap_session skips pids still protected by a live cancel handle", %{
    session_id: session_id
  } do
    {port, os_pid} = spawn_sleeper()

    on_exit(fn ->
      Cancel.unregister(session_id)
      kill_tree(os_pid)

      if Port.info(port), do: Port.close(port)
    end)

    record_spawn(session_id, os_pid, "sleep")

    :ok =
      Cancel.register(session_id, %Stateagent.Cancel.Handle{
        label: "runner:sleep:#{os_pid}",
        stop: fn -> :ok end,
        alive?: fn _ -> true end,
        kill: fn _ -> :ok end
      })

    assert [] = ProcessLedger.reap_session(session_id, 2_000)
    assert os_alive?(os_pid)
  end

  test "the boot sweep reaps recorded orphans across sessions", %{session_id: session_id} do
    {port, os_pid} = spawn_sleeper()

    on_exit(fn ->
      kill_tree(os_pid)

      if Port.info(port), do: Port.close(port)
    end)

    record_spawn(session_id, os_pid, "sleep")

    reaped = ProcessLedger.sweep_orphans(2_000)
    assert Enum.any?(reaped, &(&1.os_pid == os_pid))
    await_os_dead([os_pid])

    assert [os_reaped] = reaped_events(session_id)
    assert os_reaped.payload["reason"] == "boot_sweep"
  end

  describe "with a scripted ps" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      script_ps(dir)
    end

    test "a pid that changes hands while an earlier record is reaped is left alone", %{
      session_id: session_id,
      tmp_dir: dir
    } do
      stubborn = start_stubborn_process(dir)
      stranger = start_os_process("exec sleep 40")

      put_processes(dir, [{stubborn, 1, 2, "bash"}, {stranger, 1, 2, "sleep 40"}])

      for {os_pid, executable} <- [{stubborn, "bash"}, {stranger, "sleep"}] do
        emit_spawn(session_id, %{
          "os_pid" => os_pid,
          "executable" => executable,
          "started_at" => scripted_start(2)
        })
      end

      reaping = Task.async(fn -> ProcessLedger.reap_session(session_id, 800) end)
      # A poll by pid means the first record was signalled. It ignores
      # SIGTERM, so the second is still waiting its turn.
      await("a poll", fn -> Enum.any?(ps_calls(dir), &String.starts_with?(&1, "-p ")) end)
      put_processes(dir, [{stubborn, 1, 2, "bash"}, {stranger, 1, 9, "sleep 40"}])

      assert [%{os_pid: ^stubborn}] = Task.await(reaping, 10_000)
      assert os_alive?(stranger)
      assert [%{payload: %{"os_pid" => ^stubborn}}] = reaped_events(session_id)
    end

    test "a clock step while a tree is reaped does not close the record of a running process", %{
      session_id: session_id,
      tmp_dir: dir
    } do
      script_linux_clock(dir, 1)
      stubborn = start_stubborn_process(dir)
      put_processes(dir, [{stubborn, 1, 2, "bash"}])
      record_spawn(session_id, stubborn, "bash")
      calls = length(ps_calls(dir))

      reaping = Task.async(fn -> ProcessLedger.reap_session(session_id, 500) end)
      # Two full listings, then polls: the grace period has begun.
      await("a poll", fn -> length(ps_calls(dir)) > calls + 2 end)
      step_clock_during_ps(dir, 2, [{stubborn, 1, 3, "bash"}])

      assert [%{os_pid: ^stubborn}] = Task.await(reaping, 10_000)
      refute os_alive?(stubborn)
      assert [%{payload: %{"outcome" => "terminated"}}] = reaped_events(session_id)
    end

    test "on Linux, records of another boot or without a boot id are left alone", %{
      session_id: session_id,
      tmp_dir: dir
    } do
      os_pid = start_os_process("exec sleep 40")
      put_processes(dir, [{os_pid, 1, 2, "sleep 40"}])

      # The start time as macOS and earlier versions record it.
      record_spawn(session_id, os_pid, "sleep")
      script_linux_clock(dir, 1, "boot-a")
      record_spawn(session_id, os_pid, "sleep")
      script_linux_clock(dir, 1, "boot-b")

      assert [] = ProcessLedger.reap_session(session_id, 100)
      assert os_alive?(os_pid)
      assert reaped_events(session_id) == []

      script_linux_clock(dir, 1, "boot-a")
      assert [%{os_pid: ^os_pid}] = ProcessLedger.reap_session(session_id, 2_000)
    end
  end

  defp reaped_events(session_id) do
    session_id
    |> Events.list_session()
    |> Enum.filter(&(&1.type == "os.reaped"))
  end

  defp spawn_sleeper do
    sh = System.find_executable("sh")

    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        args: ["-c", "sleep 500"]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  defp record_spawn(session_id, os_pid, executable) do
    emit_spawn(session_id, %{
      "os_pid" => os_pid,
      "executable" => executable,
      "started_at" => ProcessTree.started_at(os_pid)
    })
  end

  defp emit_spawn(session_id, payload) do
    {:ok, event} = Events.emit(session_id, "os.spawned", payload)
    event
  end
end
