defmodule Stateagent.Delegation.CancelTest do
  use Stateagent.DataCase, async: false

  import Stateagent.DelegationHelpers

  alias Stateagent.Agent.Session
  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Delegation.Lifecycle
  alias Stateagent.Events
  alias Stateagent.Projects
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Workspaces.Workspace

  test "cancelling during a launch stops the child that then appears" do
    test_pid = self()
    parent = unique("cancel-launching")

    # Called in the tool process first, then inside the launch task.
    lookup = fn "claude" ->
      send(test_pid, {:launch_parked, self()})

      receive do
        :proceed -> :ok
      end

      {:ok, DelegationStubRunner}
    end

    ctx = context(parent, delegation_runner_lookup: lookup)
    dispatch = Task.async(fn -> run(request("hold:launching"), ctx) end)
    parked = await_parked(dispatch.pid)

    id = parent |> Events.list_session() |> hd() |> then(& &1.payload["delegation_id"])

    cancel =
      Task.async(fn -> run(%{"action" => "cancel", "delegation_id" => id}, ctx) end)

    await_cancel_intent({parent, id})
    assert Task.yield(cancel, 0) == nil
    assert count(parent, "delegation.cancelled") == 0

    send(parked, :proceed)
    assert {:ok, %{"status" => "cancelled"}} = Task.await(cancel)
    assert {:ok, %{"lifecycle" => "cancelled"}} = Task.await(dispatch)
    refute Session.whereis("delegation-" <> id)
    assert node(parent, id).status == :cancelled
    assert_cancelled_by(parent, "agent_cancelled", %{"type" => "agent", "id" => "model"})
  end

  describe "after the lifecycle restarted" do
    setup :project_parent

    test "a child it does not know is found and stopped", c do
      id = dispatch_held!("hold:unattached", c.ctx)
      forget_lifecycle()

      assert {:ok, %{"status" => "cancelled"}} =
               run(%{"action" => "cancel", "delegation_id" => id}, c.ctx)

      refute Session.whereis("delegation-" <> id)
      assert_cancelled_by(c.parent, "agent_cancelled", %{"type" => "agent", "id" => "model"})
    end

    test "a live child is stopped even though its project folder moved", c do
      id = dispatch_held!("hold:moved", c.ctx)
      forget_lifecycle()
      File.rename!(c.root, c.root <> "-moved")

      assert {:ok, %{status: :cancelled}} = Lifecycle.cancel(c.parent, id)
      refute Session.whereis("delegation-" <> id)
      assert node(c.parent, id).status == :cancelled
      assert count(c.parent, "delegation.failed") == 0
    end

    test "a child that finished and closed keeps its result, even if the folder moved", c do
      {id, runner} = dispatch_held_runner!("hold:finished", c.ctx)
      forget_lifecycle()
      child = "delegation-" <> id
      send(runner, :continue)
      assert :ok = Stateagent.Agent.await_idle(child, 5_000)
      assert :ok = Stateagent.Agent.close(child)
      File.rename!(c.root, c.root <> "-moved")

      assert {:ok, %{status: :completed}} = Lifecycle.cancel(c.parent, id)
      assert_completed_with(c.parent, id, "stub result: hold:finished")
    end
  end

  test "a child that finished before the cancel took effect is completed, with its result" do
    parent = unique("cancel-finished")
    {id, runner} = dispatch_held_runner!("hold:finished", context(parent))

    # Queue the cancel ahead of the completion, as a busy lifecycle would.
    :sys.suspend(Lifecycle)
    request = :gen_server.send_request(Lifecycle, {:cancel, parent, id, []})
    send(runner, :continue)
    assert :ok = Stateagent.Agent.await_idle("delegation-" <> id, 5_000)
    :sys.resume(Lifecycle)

    assert {:reply, {:ok, %{status: :completed}}} = :gen_server.receive_response(request, 10_000)
    _ = :sys.get_state(Lifecycle)
    assert_completed_with(parent, id, "stub result: hold:finished")
    assert count(parent, "delegation.cancelled") == 0
    assert count(parent, "delegation.completed") == 1
    refute Session.whereis("delegation-" <> id)
  end

  test "a finished child whose launch was never recorded is completed, with its result" do
    parent = unique("cancel-unrecorded")
    id = Ecto.UUID.generate()
    child = "delegation-" <> id

    {:ok, _context} =
      DelegationEvents.requested(parent, %{delegation_id: id, requested: %{objective: "done"}})

    {:ok, ^child} =
      Stateagent.Agent.start_session("done",
        session_id: child,
        runner: DelegationStubRunner,
        model_id: "claude/stub",
        test_pid: self()
      )

    assert :ok = Stateagent.Agent.await_idle(child, 5_000)
    assert {:ok, %{status: :completed}} = Lifecycle.cancel(parent, id)
    assert_completed_with(parent, id, "stub result: done")
    refute Session.whereis(child)
  end

  test "a child that failed by itself before its launch was recorded is failed, with its error" do
    parent = unique("cancel-unrecorded-failure")
    id = Ecto.UUID.generate()
    child = "delegation-" <> id

    {:ok, _context} =
      DelegationEvents.requested(parent, %{delegation_id: id, requested: %{objective: "fail"}})

    {:ok, ^child} =
      Stateagent.Agent.start_session("hold:fail:alone",
        session_id: child,
        runner: DelegationStubRunner,
        model_id: "claude/stub",
        test_pid: self()
      )

    assert_receive {:delegation_stub_started, runner, "hold:fail:alone", _workspace}
    ref = child |> Session.whereis() |> Process.monitor()
    send(runner, :continue)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 5_000

    assert {:ok, %{status: :failed, session_id: ^child}} = Lifecycle.cancel(parent, id)
    assert count(parent, "delegation.cancelled") == 0

    node = node(parent, id)
    assert node.status == :failed

    assert %{"reason" => "stub_failure", "stage" => "adapter"} =
             List.last(node.lifecycle)["partial_result"]

    assert {:ok, %{status: :failed}} = Lifecycle.cancel(parent, id)
    assert count(parent, "delegation.failed") == 1
  end

  test "an operator's cancel of a running child records that operator" do
    parent = unique("cancel-operator")
    id = dispatch_held!("hold:operator", context(parent))
    operator = Events.actor(:user, "alice")

    assert {:ok, %{status: :cancelled}} =
             Lifecycle.cancel(parent, id, provenance: Events.provenance(:user, "alice"))

    assert_cancelled_by(parent, "operator_cancelled", operator)
  end

  test "an unconfirmed stop is an error and the child stays running" do
    parent = unique("cancel-unconfirmed")
    ctx = context(parent)
    {id, _reply} = dispatch!("hold:unconfirmed", ctx)
    assert_receive {:delegation_stub_started, _runner, "hold:unconfirmed", _workspace}
    child = Session.whereis("delegation-" <> id)

    # A suspended session cannot answer within its cancel budget.
    grace = Application.get_env(:stateagent, :cancel_grace_ms)
    Application.put_env(:stateagent, :cancel_grace_ms, -9_950)

    on_exit(fn ->
      if grace,
        do: Application.put_env(:stateagent, :cancel_grace_ms, grace),
        else: Application.delete_env(:stateagent, :cancel_grace_ms)
    end)

    :sys.suspend(child)

    assert {:error, %{"code" => "cancel_unconfirmed"}} =
             run(%{"action" => "cancel", "delegation_id" => id}, ctx)

    assert node(parent, id).status == :running
    assert count(parent, "delegation.cancelled") == 0

    # The cancel was still delivered: when the child does stop, it is recorded.
    :sys.resume(child)
    await_status(parent, id, :cancelled)
    assert_cancelled_by(parent, "child_session_cancelled", %{"type" => "agent", "id" => "model"})
  end

  test "a delegation cancelled before its launch call cannot start" do
    parent = unique("cancel-first")
    id = Ecto.UUID.generate()

    {:ok, context} =
      DelegationEvents.requested(parent, %{delegation_id: id, requested: %{objective: "late"}})

    assert {:ok, %{status: :cancelled}} = Lifecycle.cancel(parent, id)

    assert {:error, :delegation_already_settled} =
             Lifecycle.launch(context, %{harness_id: "claude", model_id: "claude/stub"},
               runner_lookup: fn _ -> {:ok, DelegationStubRunner} end,
               test_pid: self()
             )

    refute Session.whereis("delegation-" <> id)
    assert {:error, :not_found} = Lifecycle.cancel(parent, Ecto.UUID.generate())
  end

  defp project_parent(_context) do
    root = Path.join(System.tmp_dir!(), unique("delegation-cancel"))
    File.mkdir_p!(root)

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(root <> "-moved")
    end)

    {:ok, project} = Projects.create_project(%{name: unique("Cancel"), folder_path: root})
    parent = unique("cancel-unattached")

    workspace = %Workspace{
      session_id: parent,
      kind: :project,
      path: project.folder_path,
      project_id: project.id
    }

    %{root: root, parent: parent, ctx: context(parent, workspace: workspace)}
  end

  defp dispatch_held!(objective, ctx), do: objective |> dispatch_held_runner!(ctx) |> elem(0)

  defp dispatch_held_runner!(objective, ctx) do
    {id, _reply} = dispatch!(objective, ctx)
    assert_receive {:delegation_stub_started, runner, ^objective, _workspace}
    {id, runner}
  end

  defp assert_cancelled_by(parent, reason, initiator) do
    assert [event] =
             Enum.filter(Events.list_session(parent), &(&1.type == "delegation.cancelled"))

    assert event.payload["reason"] == reason
    assert event.provenance["initiated_by"] == initiator
  end

  defp assert_completed_with(parent, id, text) do
    node = node(parent, id)
    assert node.status == :completed
    assert List.last(node.lifecycle)["result"]["final_text"] == text
  end

  # The tool looks the runner up once itself; release that call.
  defp await_parked(tool_pid) do
    assert_receive {:launch_parked, pid}, 5_000

    if pid == tool_pid do
      send(pid, :proceed)
      await_parked(tool_pid)
    else
      pid
    end
  end

  defp await_cancel_intent(key, attempts \\ 1_000)
  defp await_cancel_intent(_key, 0), do: flunk("the cancellation never reached the launch")

  defp await_cancel_intent(key, attempts) do
    case :sys.get_state(Lifecycle).launches[key] do
      %{cancel_from: [_ | _]} -> :ok
      _waiting -> await_cancel_intent(key, attempts - 1)
    end
  end
end
