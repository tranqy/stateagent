defmodule Stateagent.CancelTest do
  use ExUnit.Case, async: false

  import Stateagent.Test.OSHelpers

  alias Stateagent.Cancel
  alias Stateagent.Cancel.Handle

  defp sid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp stub_handle(overrides \\ []) do
    defaults = [
      label: "stub",
      stop: fn -> :token end,
      alive?: fn _token -> false end,
      kill: fn _token -> :ok end
    ]

    struct!(Handle, Keyword.merge(defaults, overrides))
  end

  describe "registry" do
    test "register/lookup/unregister roundtrip" do
      session_id = sid("sess-cancel-roundtrip")
      assert Cancel.lookup(session_id) == []

      :ok = Cancel.register(session_id, stub_handle())
      assert [%Handle{label: "stub"}] = Cancel.lookup(session_id)

      :ok = Cancel.unregister(session_id)
      assert Cancel.lookup(session_id) == []
    end

    test "several handles can share one session id" do
      session_id = sid("sess-cancel-dup")
      :ok = Cancel.register(session_id, stub_handle(label: "one"))
      :ok = Cancel.register(session_id, stub_handle(label: "two"))

      labels = session_id |> Cancel.lookup() |> Enum.map(& &1.label) |> Enum.sort()
      assert labels == ["one", "two"]
    end

    test "an entry disappears when its registering process dies" do
      session_id = sid("sess-cancel-owner-death")
      test_pid = self()

      {owner, ref} =
        spawn_monitor(fn ->
          Cancel.register(session_id, stub_handle())
          send(test_pid, :registered)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :registered
      assert [_] = Cancel.lookup(session_id)

      send(owner, :stop)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

      # Registry cleanup races our monitor; poll it out.
      await_lookup_empty(session_id)
    end
  end

  describe "stop_session/1 + reap/2" do
    test "a cooperative handle is stopped and never escalated" do
      session_id = sid("sess-cancel-coop")
      {:ok, agent} = Agent.start_link(fn -> :alive end)
      test_pid = self()

      :ok =
        Cancel.register(
          session_id,
          stub_handle(
            stop: fn ->
              Agent.update(agent, fn _ -> :dead end)
              send(test_pid, :stopped)
              :token
            end,
            alive?: fn :token -> Agent.get(agent, & &1) == :alive end,
            kill: fn :token -> send(test_pid, :killed) end
          )
        )

      tokens = Cancel.stop_session(session_id)
      assert :ok = Cancel.reap(tokens, 500)

      assert_received :stopped
      refute_received :killed
    end

    test "a stubborn handle is escalated after the grace window" do
      session_id = sid("sess-cancel-stubborn")
      test_pid = self()

      :ok =
        Cancel.register(
          session_id,
          stub_handle(
            stop: fn ->
              send(test_pid, :stopped)
              :token
            end,
            alive?: fn :token -> true end,
            kill: fn :token -> send(test_pid, :killed) end
          )
        )

      tokens = Cancel.stop_session(session_id)
      assert :ok = Cancel.reap(tokens, 100)

      assert_received :stopped
      assert_received :killed
    end

    test "a raising handle cannot derail the cancel" do
      session_id = sid("sess-cancel-raising")

      :ok =
        Cancel.register(
          session_id,
          stub_handle(
            stop: fn -> raise "boom" end,
            alive?: fn _ -> raise "boom" end,
            kill: fn _ -> raise "boom" end
          )
        )

      tokens = Cancel.stop_session(session_id)
      assert [{%Handle{}, nil}] = tokens
      assert :ok = Cancel.reap(tokens, 100)
    end

    test "with no handles registered everything is a no-op" do
      assert Cancel.stop_session(sid("sess-cancel-empty")) == []
      assert :ok = Cancel.reap([], 0)
    end
  end

  describe "register_tree/4" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      script_ps(dir)
      os_pid = start_os_process("exec sleep 40")
      put_processes(dir, [{os_pid, 1, 2, "sleep 40"}])
      {:ok, os_pid: os_pid}
    end

    test "never leaves a moment without a handle, and ends with one", %{os_pid: os_pid} do
      for _ <- 1..50 do
        session_id = sid("sess-cancel-gap")
        watchers = for _ <- 1..3, do: Task.async(fn -> watch_for_gap(session_id, false) end)

        assert Cancel.register_tree(session_id, "tree", os_pid) == scripted_start(2)
        assert [%Handle{label: "tree"}] = Cancel.lookup(session_id)
        Enum.each(watchers, &send(&1.pid, :stop))
        assert Task.await_many(watchers) == [:no_gap, :no_gap, :no_gap]
        Cancel.unregister(session_id)
      end
    end

    test "keeps other handles of the same process", %{os_pid: os_pid} do
      session_id = sid("sess-cancel-others")
      :ok = Cancel.register(session_id, stub_handle(label: "other"))
      Cancel.register_tree(session_id, "tree", os_pid)

      labels = session_id |> Cancel.lookup() |> Enum.map(& &1.label) |> Enum.sort()
      assert labels == ["other", "tree"]
    end

    # Polls in a tight loop: once a handle was seen, there must always be one.
    defp watch_for_gap(session_id, seen?) do
      receive do
        :stop -> :no_gap
      after
        0 ->
          case Cancel.lookup(session_id) do
            [] when seen? -> :gap
            handles -> watch_for_gap(session_id, handles != [])
          end
      end
    end
  end

  describe "stop_task/4" do
    test "also stops work registered while the task is given time to finish" do
      session_id = sid("sess-cancel-drain")
      test_pid = self()

      handle = fn name ->
        stub_handle(
          stop: fn ->
            send(test_pid, {:stopped, name, self()})
            name
          end,
          alive?: fn _token -> true end,
          kill: fn token -> send(test_pid, {:killed, token}) end
        )
      end

      {:ok, task} =
        Task.Supervisor.start_child(Stateagent.ToolTaskSupervisor, fn ->
          Cancel.register(session_id, handle.(:first))
          send(test_pid, :ready)

          receive do
            :register_more -> Cancel.register(session_id, handle.(:second))
          end

          receive do
            :never -> :ok
          end
        end)

      assert_receive :ready
      stopping = Task.async(fn -> Cancel.stop_task(session_id, task, 300, 50) end)

      # The handles were collected; the drain has begun.
      assert_receive {:stopped, :first, _}
      send(task, :register_more)

      assert :ok = Task.await(stopping)
      assert_received {:stopped, :second, _}
      assert_received {:killed, :first}
      assert_received {:killed, :second}
      refute_received {:stopped, _name, _pid}
      refute Process.alive?(task)
    end
  end

  defp await_lookup_empty(session_id, attempts \\ 1000) do
    if Cancel.lookup(session_id) == [] do
      :ok
    else
      assert attempts > 0, "registry entry for #{session_id} never disappeared"

      receive do
      after
        5 -> :ok
      end

      await_lookup_empty(session_id, attempts - 1)
    end
  end
end
