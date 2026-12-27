defmodule Stateagent.Delegation.AcknowledgementTest do
  use Stateagent.DataCase, async: false

  import Stateagent.DelegationHelpers

  alias Stateagent.Delegation.{Lifecycle, Preference}
  alias Stateagent.Events
  alias Stateagent.Projects
  alias Stateagent.Test.GuardedDelegationRunner
  alias Stateagent.Workspaces.Workspace

  setup do
    root = Path.join(System.tmp_dir!(), unique("delegation-ack"))
    File.mkdir_p!(root)
    {:ok, project} = Projects.create_project(%{name: unique("Ack"), folder_path: root})

    on_exit(fn ->
      File.rm_rf!(root)
      Application.delete_env(:stateagent, :guarded_delegation_mode)
    end)

    parent = unique("ack-parent")

    workspace = %Workspace{
      session_id: parent,
      kind: :project,
      path: project.folder_path,
      project_id: project.id
    }

    lookup = fn "claude" -> {:ok, GuardedDelegationRunner} end
    ctx = context(parent, workspace: workspace, delegation_runner_lookup: lookup)

    opts = [workspace: workspace, runner_lookup: lookup, test_pid: self()]
    %{parent: parent, ctx: ctx, opts: opts, project: project}
  end

  test "a broad mode waits with the exact context instead of failing", c do
    {id, reply} = dispatch!("broad", c.ctx)

    assert reply["lifecycle"] == "awaiting_acknowledgement"
    assert reply["message"] =~ "Waiting for the operator"
    refute_received {:delegation_stub_started, _pid, _objective, _workspace}

    node = node(c.parent, id)
    assert node.status == :awaiting_acknowledgement

    assert %{
             "permission_mode_id" => "stub/guarded",
             "semantic_fingerprint" => %{"value" => _},
             "workspace" => workspace
           } = node.acknowledgement.context

    assert workspace["path"] == c.project.folder_path
    assert workspace["project_id"] == c.project.id
    assert %{"commands" => "allowed", "label" => "Guarded"} = node.acknowledgement.permission_mode
    assert count(c.parent, "delegation.failed") == 0

    for action <- ~w(status result) do
      assert {:ok, seen} = run(%{"action" => action, "delegation_id" => id}, c.ctx)
      assert seen["status"] == "awaiting_acknowledgement"
      assert seen["message"] =~ "has not started"
    end
  end

  test "approval launches the full task once, on the original budget unit", c do
    {id, _reply} = dispatch!("approved", c.ctx)
    request = node(c.parent, id).acknowledgement

    assert {:ok, %{status: status}} = approve(c, id, request.event_id)
    assert status in [:running, :completed]
    assert_receive {:delegation_stub_started, _pid, "approved", workspace}
    assert workspace.path == c.project.folder_path

    node = await_status(c.parent, id, :completed)
    assert node.acknowledgement.decision["outcome"] == "approved"
    assert node.acknowledgement.decision["actor"] == "alice"
    assert node.acknowledgement.decision["acknowledgement"] == request.context

    decided = Enum.find(Events.list_session(c.parent), &(&1.type == "delegation.user_decided"))
    assert decided.provenance["actor"]["id"] == "alice"

    # A second tab or a double click.
    assert {:error, :already_decided} = approve(c, id, request.event_id)
    assert count(c.parent, "delegation.launched") == 1
    assert count(c.parent, "delegation.requested") == 1
    close_child(id)
  end

  test "a waiting child keeps its delegation capabilities when a sibling is dispatched", c do
    ctx = Keyword.put(c.ctx, :delegation_limits, %{max_depth: 2, max_budget: 2})
    {id, _reply} = dispatch!("waiting", ctx)
    {_sibling, _reply} = dispatch!("sibling", ctx)

    assert {:ok, _child} = approve(c, id, node(c.parent, id).acknowledgement.event_id)
    assert_receive {:delegation_stub_capabilities, profiles, models}
    assert profiles == ["claude"]
    assert models == %{"claude" => ["claude/stub"]}
    await_status(c.parent, id, :completed)
    close_child(id)
  end

  test "simultaneous approvals launch once", c do
    {id, _reply} = dispatch!("double", c.ctx)
    event_id = node(c.parent, id).acknowledgement.event_id

    results =
      1..2
      |> Task.async_stream(fn _ -> approve(c, id, event_id) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :already_decided} in results
    await_status(c.parent, id, :completed)
    assert count(c.parent, "delegation.launched") == 1
    close_child(id)
  end

  test "no verified operator, no approval", c do
    {id, _reply} = dispatch!("anonymous", c.ctx)
    event_id = node(c.parent, id).acknowledgement.event_id

    for operator <- [nil, ""] do
      assert {:error, :operator_identity_required} =
               Lifecycle.acknowledge(c.parent, id, event_id, :approve, operator, c.opts)
    end

    assert node(c.parent, id).status == :awaiting_acknowledgement
  end

  test "the model cannot approve through delegation_decide", c do
    {id, _reply} = dispatch!("model", c.ctx)

    assert {:error, %{"code" => "decision_rejected", "detail" => detail}} =
             run(
               %{
                 "action" => "decide",
                 "delegation_id" => id,
                 "decision" => "approve",
                 "harness_id" => "claude",
                 "model_id" => "claude/stub"
               },
               c.ctx
             )

    assert detail =~ "cannot be approved with a tool"
    assert node(c.parent, id).status == :awaiting_acknowledgement
  end

  test "rejecting or cancelling settles it, and a later approval is refused", c do
    {rejected, _reply} = dispatch!("reject", c.ctx)
    event_id = node(c.parent, rejected).acknowledgement.event_id

    assert {:ok, %{status: :cancelled}} =
             Lifecycle.acknowledge(c.parent, rejected, event_id, :reject, "alice", c.opts)

    assert {:error, :already_decided} = approve(c, rejected, event_id)

    other = unique("ack-cancel")
    ctx = Keyword.put(c.ctx, :session_id, other)
    {cancelled, _reply} = dispatch!("cancel", ctx)
    event_id = node(other, cancelled).acknowledgement.event_id

    assert {:ok, %{"status" => "cancelled"}} =
             run(%{"action" => "cancel", "delegation_id" => cancelled}, ctx)

    assert {:error, :already_decided} =
             Lifecycle.acknowledge(other, cancelled, event_id, :approve, "alice", c.opts)

    # Settled without starting, but the budget unit stays spent.
    assert {:error, %{"code" => "delegation_limit"}} = run(request("again"), ctx)

    refute_received {:delegation_stub_started, _pid, _objective, _workspace}
  end

  test "a changed mode asks again and the old request is dead", c do
    {id, _reply} = dispatch!("changed", c.ctx)
    old = node(c.parent, id).acknowledgement
    Application.put_env(:stateagent, :guarded_delegation_mode, network: :allowed)

    assert {:ok, %{status: :awaiting_acknowledgement}} = approve(c, id, old.event_id)
    refute_received {:delegation_stub_started, _pid, _objective, _workspace}

    new = node(c.parent, id).acknowledgement
    refute new.event_id == old.event_id
    refute new.context["semantic_fingerprint"] == old.context["semantic_fingerprint"]
    assert new.context["workspace"] == old.context["workspace"]
    assert new.permission_mode["network"] == "allowed"
    assert new.decision == nil

    assert {:error, :stale_acknowledgement} = approve(c, id, old.event_id)
    assert {:ok, _child} = approve(c, id, new.event_id)
    await_status(c.parent, id, :completed)
    close_child(id)
  end

  test "a mode that became narrower still asks again", c do
    {id, _reply} = dispatch!("narrower", c.ctx)
    old = node(c.parent, id).acknowledgement

    Application.put_env(:stateagent, :guarded_delegation_mode,
      commands: :prompt,
      confirmation: :none
    )

    assert {:ok, %{status: :awaiting_acknowledgement}} = approve(c, id, old.event_id)
    refute_received {:delegation_stub_started, _pid, _objective, _workspace}

    new = node(c.parent, id).acknowledgement
    assert new.permission_mode["commands"] == "prompt"
    assert {:ok, _child} = approve(c, id, new.event_id)
    await_status(c.parent, id, :completed)
    close_child(id)
  end

  test "a moved workspace asks again", c do
    {id, _reply} = dispatch!("moved", c.ctx)
    old = node(c.parent, id).acknowledgement
    moved = c.project.folder_path <> "-moved"
    File.mkdir_p!(moved)
    on_exit(fn -> File.rm_rf!(moved) end)
    {:ok, _project} = Projects.update_project(c.project, %{folder_path: moved})

    assert {:ok, %{status: :awaiting_acknowledgement}} = approve(c, id, old.event_id)
    new = node(c.parent, id).acknowledgement
    assert Path.basename(new.context["workspace"]["path"]) == Path.basename(moved)
    refute_received {:delegation_stub_started, _pid, _objective, _workspace}
  end

  test "a pending request survives a restart and still launches every field", c do
    {id, _reply} = dispatch!("restarted", c.ctx)
    forget_lifecycle()

    assert {:ok, []} = Lifecycle.restore(c.parent)
    request = node(c.parent, id).acknowledgement
    assert {:ok, _child} = approve(c, id, request.event_id)

    assert_receive {:delegation_stub_prompt, prompt}

    assert prompt == """
           ## Objective

           restarted

           ## Context

           the repository

           ## Constraints

           read-only

           ## Expected output

           a short report\
           """

    await_status(c.parent, id, :completed)
    close_child(id)
  end

  test "an ask-first choice and the acknowledgement are separate decisions", c do
    {:ok, ask_first} =
      Preference.new(scope: :session, scope_id: c.parent, routing_mode: :ask_first)

    ctx = Keyword.put(c.ctx, :delegation_preferences, [ask_first])
    {id, reply} = dispatch!("two steps", ctx)
    assert reply["lifecycle"] == "pending"
    assert {:error, :not_pending} = approve(c, id, "no-request-yet")

    selection = %{harness_id: "claude", model_id: "claude/stub"}

    assert {:ok, %{status: :awaiting_acknowledgement}} =
             Lifecycle.decide(c.parent, id, :approve, selection, c.opts)

    node = node(c.parent, id)
    assert node.decision["outcome"] == "approved"
    assert node.acknowledgement.decision == nil

    assert {:error, :operator_acknowledgement_required} =
             Lifecycle.decide(c.parent, id, :approve, selection, c.opts)

    assert {:ok, _child} = approve(c, id, node.acknowledgement.event_id)
    node = await_status(c.parent, id, :completed)
    refute node.decision["kind"]
    assert node.acknowledgement.decision["kind"] == "permission_acknowledgement"

    assert {:error, :already_decided} =
             Lifecycle.decide(c.parent, id, :approve, selection, c.opts)

    close_child(id)
  end

  defp approve(c, id, event_id),
    do: Lifecycle.acknowledge(c.parent, id, event_id, :approve, "alice", c.opts)
end
