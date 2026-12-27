defmodule Stateagent.Delegation.ChildOutcomeTest do
  use Stateagent.DataCase, async: false

  import Stateagent.DelegationHelpers

  alias Stateagent.Delegation.{Lifecycle, Restore}
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Projects
  alias Stateagent.Workspaces.Workspace

  describe "latest_child_outcome/2" do
    test "a trailing error settles a child only once its session has stopped" do
      events = [event("turn.started"), event("error", %{"stage" => "adapter"})]
      assert Restore.latest_child_outcome(events, :alive) == nil
      assert {:failed, %{type: "error"}} = Restore.latest_child_outcome(events, :stopped)
    end

    test "a tool error never settles a child" do
      events = [event("turn.started"), event("error", %{"stage" => "tool.call"})]
      assert Restore.latest_child_outcome(events, :alive) == nil
      assert Restore.latest_child_outcome(events, :stopped) == nil
    end

    test "completion after an error wins, and ending an idle session keeps it" do
      events = [event("turn.started"), event("error"), event("turn.completed")]

      for reason <- ~w(closed idle_timeout cancelled) do
        ended = events ++ [event("session.ended", %{"reason" => reason})]
        assert {:completed, _event} = Restore.latest_child_outcome(ended, :stopped)
      end
    end

    test "a new message reopens a completed child" do
      events = [event("turn.completed"), event("message.user")]
      assert Restore.latest_child_outcome(events, :alive) == nil

      cancelled = events ++ [event("session.ended", %{"reason" => "cancelled"})]
      assert {:cancelled, _event} = Restore.latest_child_outcome(cancelled, :stopped)
    end
  end

  test "a child that recovers from errors is reported as completed" do
    parent = unique("recover")
    {id, _reply} = dispatch!("recover:live", context(parent))
    assert_receive {:delegation_stub_errored, runner}
    _ = :sys.get_state(Lifecycle)
    assert node(parent, id).status == :running

    send(runner, :continue)
    await_status(parent, id, :completed)
    assert count(parent, "delegation.failed") == 0
    close_child(id)
  end

  test "completing a child does not load the rest of its log" do
    parent = unique("long-log")
    {id, _reply} = dispatch!("hold:long", context(parent))
    assert_receive {:delegation_stub_started, runner, "hold:long", _workspace}
    child = "delegation-" <> id
    for n <- 1..50, do: {:ok, _event} = Events.emit(child, "llm.response", %{"n" => n})
    _ = :sys.get_state(Lifecycle)

    test_pid = self()
    lifecycle = Process.whereis(Lifecycle)
    handler = unique("long-log")

    # The handler runs in the process that made the query.
    :telemetry.attach(
      handler,
      [:stateagent, :repo, :query],
      fn _event, _measurements, %{result: result}, _config ->
        with true <- self() == lifecycle, {:ok, %{num_rows: rows}} <- result do
          send(test_pid, if(rows >= 50, do: {:whole_log, rows}, else: {:rows, rows}))
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    send(runner, :continue)
    await_status(parent, id, :completed)
    _ = :sys.get_state(Lifecycle)
    :telemetry.detach(handler)

    assert_received {:rows, _rows}
    refute_received {:whole_log, _rows}
    close_child(id)
  end

  test "restoration agrees that a recovering child is still running" do
    root = Path.join(System.tmp_dir!(), unique("delegation-outcome"))
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, project} = Projects.create_project(%{name: unique("Outcome"), folder_path: root})
    parent = unique("recover-restored")

    workspace = %Workspace{
      session_id: parent,
      kind: :project,
      path: project.folder_path,
      project_id: project.id
    }

    {id, _reply} = dispatch!("recover:restored", context(parent, workspace: workspace))
    assert_receive {:delegation_stub_errored, runner}
    _ = :sys.get_state(Lifecycle)
    forget_lifecycle()

    assert {:ok, [%{status: :running}]} = Lifecycle.restore(parent)
    send(runner, :continue)
    await_status(parent, id, :completed)
    close_child(id)
  end

  test "an unrecoverable error is reported as failed, with its reason" do
    parent = unique("fail")
    {id, _reply} = dispatch!("fail:live", context(parent))
    node = await_status(parent, id, :failed)
    assert List.last(node.lifecycle)["partial_result"]["reason"] == "stub_failure"
    assert Events.list_session("delegation-" <> id) != []
  end

  defp event(type, payload \\ %{}), do: %Event{type: type, payload: payload}
end
