defmodule Stateagent.Delegation.WorkspaceInheritanceTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{CapabilityProfile, Events, HarnessIdentity, Lifecycle}
  alias Stateagent.{Projects, Repository, Workspaces}
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation
  alias Stateagent.Workspaces.Workspace

  setup do
    project_root =
      Path.join(System.tmp_dir!(), "delegation-workspace-project-#{Ecto.UUID.generate()}")

    File.mkdir_p!(project_root)

    {:ok, project} =
      Projects.create_project(%{name: "Delegation workspace", folder_path: project_root})

    on_exit(fn -> File.rm_rf!(project_root) end)
    %{project: project}
  end

  test "project children re-resolve the same canonical project identity", %{project: project} do
    parent_id = "project-parent-#{Ecto.UUID.generate()}"
    {:ok, parent_workspace} = Workspaces.resolve_new(parent_id, project.id)

    {child_id, child_workspace, lineage} = dispatch(parent_id, parent_workspace, "project")

    assert child_workspace == %Workspace{
             session_id: child_id,
             kind: :project,
             path: parent_workspace.path,
             project_id: project.id
           }

    assert lineage["relationship"] == "same_project"
    assert lineage["parent"] == public_workspace(parent_workspace)
    assert lineage["child"] == public_workspace(child_workspace)
  end

  test "a temporary child receives a distinct repository-owned workspace with durable lineage" do
    parent_id = "temporary-parent-#{Ecto.UUID.generate()}"
    {:ok, parent_workspace} = Workspaces.resolve_new(parent_id, nil)

    {child_id, child_workspace, lineage} = dispatch(parent_id, parent_workspace, "temporary")

    assert child_workspace.kind == :temporary
    assert child_workspace.session_id == child_id
    assert child_workspace.path == Path.join(Repository.temporary_root(), child_id)
    refute child_workspace.path == parent_workspace.path
    assert File.dir?(parent_workspace.path)
    assert File.dir?(child_workspace.path)
    assert {:ok, canonical_child_path} = Projects.canonical_directory(child_workspace.path)
    assert canonical_child_path == child_workspace.path

    assert lineage["relationship"] == "isolated_child"
    assert lineage["delegation_id"] == String.replace_prefix(child_id, "delegation-", "")
    assert lineage["parent"] == public_workspace(parent_workspace)
    assert lineage["child"] == public_workspace(child_workspace)

    child_events = Stateagent.Events.list_session(child_id)
    assert {:ok, ^child_workspace} = Workspaces.fold(child_events)
    assert {:ok, ^child_workspace} = Workspaces.preview_restoration(child_id, child_events)
  end

  test "concurrent temporary children receive distinct retained paths and restore exact identities" do
    parent_id = "concurrent-parent-#{Ecto.UUID.generate()}"
    {:ok, parent_workspace} = Workspaces.resolve_new(parent_id, nil)
    tree_id = "workspace-tree-#{Ecto.UUID.generate()}"

    tasks =
      for label <- ~w(one two) do
        Task.async(fn ->
          dispatch(parent_id, parent_workspace, label,
            delegation_limits: %{tree_id: tree_id, depth: 0, max_depth: 1, max_budget: 2}
          )
        end)
      end

    results = Task.await_many(tasks)
    paths = Enum.map(results, fn {_child_id, workspace, _lineage} -> workspace.path end)
    assert length(Enum.uniq(paths)) == 2

    for {child_id, workspace, lineage} <- results do
      assert workspace.path == Path.join(Repository.temporary_root(), child_id)
      assert lineage["relationship"] == "isolated_child"
      assert File.dir?(workspace.path)

      assert {:ok, ^workspace} =
               Workspaces.preview_restoration(child_id, Stateagent.Events.list_session(child_id))
    end

    :sys.replace_state(Lifecycle, fn state -> %{state | children: %{}} end)
    assert {:ok, restored} = Lifecycle.restore(parent_id)

    assert Enum.sort(Enum.map(restored, & &1.session_id)) ==
             Enum.sort(Enum.map(results, fn {child_id, _workspace, _lineage} -> child_id end))

    for {_child_id, path} <- Enum.zip(Enum.map(results, &elem(&1, 0)), paths),
        do: assert(File.dir?(path))
  end

  defp dispatch(parent_id, parent_workspace, label, extra_context \\ []) do
    context =
      [
        session_id: parent_id,
        workspace: parent_workspace,
        test_pid: self(),
        delegation_profiles: [profile()],
        delegation_models: %{"claude" => ["claude/stub"]},
        delegation_runner_lookup: fn "claude" -> {:ok, DelegationStubRunner} end
      ]
      |> Keyword.merge(extra_context)

    assert {:ok, encoded} = Delegation.run(request("dispatch:#{label}"), context)
    decoded = Jason.decode!(encoded)
    child_id = decoded["child"]["session_id"]
    assert_receive {:delegation_stub_started, _pid, "dispatch:" <> ^label, child_workspace}
    assert_eventually(parent_id, decoded["delegation_id"])

    node =
      Events.fold(Stateagent.Events.list_session(parent_id)).delegations[decoded["delegation_id"]]

    launched = Enum.find(node.lifecycle, &(&1["workspace_lineage"] != nil))
    {child_id, child_workspace, launched["workspace_lineage"]}
  end

  defp assert_eventually(parent_id, delegation_id, attempts \\ 50)

  defp assert_eventually(_parent_id, _delegation_id, 0), do: flunk("delegation did not finish")

  defp assert_eventually(parent_id, delegation_id, attempts) do
    node = Events.fold(Stateagent.Events.list_session(parent_id)).delegations[delegation_id]

    if node.status == :completed do
      :ok
    else
      _ = :sys.get_state(Lifecycle)
      assert_eventually(parent_id, delegation_id, attempts - 1)
    end
  end

  defp request(objective) do
    %{
      "objective" => objective,
      "context" => "repository",
      "constraints" => "bounded",
      "expected_output" => "result",
      "routing_requirements" => %{},
      "harness_id" => "claude",
      "model_id" => "claude/stub"
    }
  end

  defp profile do
    {:ok, identity} = HarnessIdentity.new(id: "claude", kind: :external, label: "Claude")
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: :available)
    profile
  end

  defp public_workspace(workspace) do
    %{
      "session_id" => workspace.session_id,
      "kind" => Atom.to_string(workspace.kind),
      "path" => workspace.path,
      "project_id" => workspace.project_id
    }
  end
end
