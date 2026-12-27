defmodule Stateagent.Delegation.LiveChildRestoreTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent.Session
  alias Stateagent.Delegation.{CapabilityProfile, Events, HarnessIdentity, Lifecycle}
  alias Stateagent.Projects
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  setup do
    root = Path.join(System.tmp_dir!(), "delegation-live-restore-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, project} = Projects.create_project(%{name: "Live restore", folder_path: root})
    on_exit(fn -> File.rm_rf!(root) end)
    %{project: project}
  end

  test "a Lifecycle crash reattaches to the exact running child without relaunch", %{
    project: project
  } do
    {parent, id, runner_task} = launch_held(project, "crash")
    requested_before = delegation_request_count(parent)

    restart_lifecycle()

    assert {:ok, [%{session_id: child_id, status: :running}]} = Lifecycle.restore(parent)
    assert child_id == "delegation-#{id}"
    assert Session.whereis(child_id)
    refute_receive {:delegation_stub_started, _pid, _prompt, _workspace}
    assert delegation_request_count(parent) == requested_before

    send(runner_task, :continue)
    assert_eventually(parent, &(&1.status == :completed))

    lifecycle = only_node(parent).lifecycle
    assert List.last(lifecycle)["result"]["final_text"] == "stub result: hold:crash"
  end

  test "a live child is reattached, not failed, when its project folder moved", %{
    project: project
  } do
    {parent, _id, runner_task} = launch_held(project, "moved")
    moved = project.folder_path <> "-moved"
    on_exit(fn -> File.rm_rf!(moved) end)
    File.rename!(project.folder_path, moved)
    forget_lifecycle_handles()

    assert {:ok, [%{status: :running}]} = Lifecycle.restore(parent)
    send(runner_task, :continue)
    assert_eventually(parent, &(&1.status == :completed))
  end

  test "a continuation ignores the previous turn's late completion", %{project: project} do
    {parent, id, runner_task} = launch_held(project, "first-turn")
    child = "delegation-" <> id

    # Queue the continuation ahead of the first turn's completion.
    :sys.suspend(Lifecycle)
    request = :gen_server.send_request(Lifecycle, {:continue, parent, id, "second"})
    send(runner_task, :continue)
    assert :ok = Stateagent.Agent.await_idle(child, 5_000)
    :sys.resume(Lifecycle)

    assert {:reply, {:ok, %{status: :running}}} = :gen_server.receive_response(request, 5_000)
    assert :ok = Stateagent.Agent.await_idle(child, 5_000)
    assert_eventually(parent, &(&1.status == :completed))
    _ = :sys.get_state(Lifecycle)

    result = List.last(only_node(parent).lifecycle)["result"]
    assert result["final_text"] == "stub result: continued:second"
    assert :ok = Stateagent.Agent.close(child)
  end

  test "concurrent duplicate restore is idempotent and a terminal race is folded once", %{
    project: project
  } do
    {parent, _id, runner_task} = launch_held(project, "race")
    forget_lifecycle_handles()

    caller = self()

    refs =
      for _ <- 1..2 do
        ref = make_ref()

        start_supervised!(
          Supervisor.child_spec(
            {Task, fn -> send(caller, {ref, Lifecycle.restore(parent)}) end},
            id: ref
          )
        )

        ref
      end

    Enum.each(refs, fn ref -> assert_receive {^ref, {:ok, [_]}} end)
    send(runner_task, :continue)
    assert_eventually(parent, &(&1.status == :completed))

    completed =
      parent
      |> Stateagent.Events.list_session()
      |> Enum.count(&(&1.type == "delegation.completed"))

    assert completed == 1
  end

  test "real continuation and progress actions produce normalized transitions", %{
    project: project
  } do
    parent = "delegation-continuation-#{Ecto.UUID.generate()}"

    assert {:ok, encoded} =
             Delegation.run(request("first"), context(parent, project))

    id = Jason.decode!(encoded)["delegation_id"]
    assert_receive {:delegation_stub_started, _runner_task, "first", _workspace}
    assert_eventually(parent, &(&1.status == :completed))

    restart_lifecycle()
    assert {:ok, [%{status: :completed}]} = Lifecycle.restore(parent)

    assert {:ok, %{status: :running}} = Lifecycle.continue(parent, id, "again")
    assert_receive {:delegation_stub_continued, %{prompt: "first"}, "again"}
    assert_receive {:delegation_stub_started, _runner_task, "continued:again", _workspace}
    _ = :sys.get_state(Lifecycle)

    assert_eventually(parent, fn node ->
      node.status == :completed and
        Enum.any?(node.lifecycle, &(&1["action"] == "message_sent"))
    end)

    node = only_node(parent)
    assert Enum.count(node.lifecycle, &(&1["action"] == "message_sent")) == 1
    assert Enum.count(node.lifecycle, &(&1["child_event"] == "message.user")) == 1

    [continued] =
      parent
      |> Stateagent.Events.list_session()
      |> Enum.filter(&(&1.type == "delegation.continued"))

    previous =
      Enum.find_index(
        Stateagent.Events.list_session(parent),
        &(&1.event_id == continued.event_id)
      )

    assert previous > 0
  end

  test "a completed child can be continued repeatedly without a restart", %{project: project} do
    parent = "delegation-repeat-#{Ecto.UUID.generate()}"
    assert {:ok, encoded} = Delegation.run(request("first"), context(parent, project))
    id = Jason.decode!(encoded)["delegation_id"]
    child = "delegation-" <> id
    assert_eventually(parent, &(&1.status == :completed))

    for message <- ~w(second third) do
      assert :ok = Stateagent.Agent.await_idle(child, 5_000)
      assert {:ok, %{status: :running}} = Lifecycle.continue(parent, id, message)
      assert :ok = Stateagent.Agent.await_idle(child, 5_000)
      assert_eventually(parent, &(&1.status == :completed))

      result = List.last(only_node(parent).lifecycle)["result"]
      assert result["final_text"] == "stub result: continued:" <> message
    end

    # One subscription at a time: each turn is seen exactly once.
    types = Enum.map(Stateagent.Events.list_session(parent), & &1.type)
    assert Enum.count(types, &(&1 == "delegation.completed")) == 3
    assert Enum.count(types, &(&1 == "delegation.progressed")) == 2
    assert :ok = Stateagent.Agent.close(child)
  end

  test "an unrecoverable child is failed visibly with exact workspace attribution", %{
    project: project
  } do
    {parent, id, _runner_task} = launch_held(project, "dead")
    child_id = "delegation-#{id}"

    forget_lifecycle_handles()
    child_pid = Session.whereis(child_id)
    child_ref = Process.monitor(child_pid)
    Process.exit(child_pid, :kill)
    assert_receive {:DOWN, ^child_ref, :process, ^child_pid, :killed}

    assert {:ok, [%{status: :failed}]} = Lifecycle.restore(parent)
    node = only_node(parent)
    failure = List.last(node.lifecycle)
    assert failure["reason"] == "live_child_restore_failed"
    assert failure["restore_error"] =~ "child_session_not_running"
    assert failure["retry"] == "explicit_new_delegation_required"

    {:ok, workspace} =
      child_id
      |> Stateagent.Events.list_session()
      |> Stateagent.Workspaces.fold()

    assert workspace.session_id == child_id
    assert workspace.path == project.folder_path
  end

  test "reattached children remain cancellable and report runner failure", %{project: project} do
    {cancel_parent, cancel_id, _runner_task} = launch_held(project, "cancel-restored")
    forget_lifecycle_handles()
    assert {:ok, [%{status: :running}]} = Lifecycle.restore(cancel_parent)
    assert {:ok, %{status: :cancelled}} = Lifecycle.cancel(cancel_parent, cancel_id)
    assert only_node(cancel_parent).status == :cancelled

    {fail_parent, _fail_id, runner_task} = launch_held(project, "fail:restored")
    forget_lifecycle_handles()
    assert {:ok, [%{status: :running}]} = Lifecycle.restore(fail_parent)
    send(runner_task, :continue)
    assert_eventually(fail_parent, &(&1.status == :failed))

    failure = List.last(only_node(fail_parent).lifecycle)
    assert failure["partial_result"]["reason"] == "stub_failure"
    assert failure["retry"] == "explicit_new_delegation_required"
  end

  defp launch_held(project, suffix) do
    parent = "delegation-live-#{suffix}-#{Ecto.UUID.generate()}"
    assert {:ok, encoded} = Delegation.run(request("hold:#{suffix}"), context(parent, project))
    id = Jason.decode!(encoded)["delegation_id"]
    assert_receive {:delegation_stub_started, runner_task, "hold:" <> ^suffix, _workspace}
    {parent, id, runner_task}
  end

  defp restart_lifecycle do
    pid = Process.whereis(Lifecycle)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert Supervisor.restart_child(Stateagent.Supervisor, Stateagent.Delegation.Lifecycle) in [
             {:error, :running},
             {:error, :restarting}
           ]

    _ = :sys.get_state(Lifecycle)
  end

  defp forget_lifecycle_handles do
    :sys.replace_state(Lifecycle, fn state -> %{state | children: %{}} end)
    _ = :sys.get_state(Lifecycle)
  end

  defp delegation_request_count(parent),
    do: Enum.count(Stateagent.Events.list_session(parent), &(&1.type == "delegation.requested"))

  defp request(objective) do
    %{
      "objective" => objective,
      "context" => "repository",
      "constraints" => "bounded",
      "expected_output" => "result",
      "harness_id" => "claude",
      "model_id" => "claude/stub",
      "routing_requirements" => %{}
    }
  end

  defp context(parent, project) do
    {:ok, identity} = HarnessIdentity.new(id: "claude", kind: :external, label: "Claude")
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: :available)

    [
      session_id: parent,
      workspace: %Stateagent.Workspaces.Workspace{
        session_id: parent,
        kind: :project,
        path: project.folder_path,
        project_id: project.id
      },
      test_pid: self(),
      delegation_profiles: [profile],
      delegation_models: %{"claude" => ["claude/stub"]},
      delegation_runner_lookup: fn "claude" -> {:ok, DelegationStubRunner} end
    ]
  end

  defp only_node(parent) do
    [node] =
      parent
      |> Stateagent.Events.list_session()
      |> Events.fold()
      |> Map.fetch!(:delegations)
      |> Map.values()

    node
  end

  defp assert_eventually(parent, predicate, attempts \\ 100)
  defp assert_eventually(_parent, _predicate, 0), do: flunk("delegation state did not converge")

  defp assert_eventually(parent, predicate, attempts) do
    if predicate.(only_node(parent)) do
      :ok
    else
      _ = :sys.get_state(Lifecycle)
      assert_eventually(parent, predicate, attempts - 1)
    end
  end
end
