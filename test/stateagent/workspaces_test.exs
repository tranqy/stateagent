defmodule Stateagent.WorkspacesTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Projects
  alias Stateagent.Repository
  alias Stateagent.Workspaces
  alias Stateagent.Workspaces.Error
  alias Stateagent.Workspaces.Workspace

  setup do
    id = "workspace-test-#{Ecto.UUID.generate()}"
    path = Path.join(Repository.temporary_root(), id)
    on_exit(fn -> File.rm_rf!(path) end)
    %{id: id, path: path}
  end

  test "repository root defaults from the loaded OTP application, not source metadata" do
    previous = Application.get_env(:stateagent, :repository_root)
    Application.delete_env(:stateagent, :repository_root)
    on_exit(fn -> restore_repository_root(previous) end)

    app_dir = Application.app_dir(:stateagent)
    expected = app_dir |> Path.dirname() |> Path.dirname() |> Path.dirname() |> Path.dirname()

    assert Repository.default_root() == expected
    assert Repository.root() == expected
    assert Repository.temporary_root() == Path.join(expected, ".tmp")
  end

  test "repository root accepts a runtime absolute-path override" do
    previous = Application.get_env(:stateagent, :repository_root)
    override = Path.join(System.tmp_dir!(), "stateagent-root-#{Ecto.UUID.generate()}")
    File.mkdir_p!(override)

    on_exit(fn ->
      restore_repository_root(previous)
      File.rm_rf!(override)
    end)

    Application.put_env(:stateagent, :repository_root, override)

    assert Repository.root() == Projects.canonical_directory(override) |> elem(1)
    assert Repository.temporary_root() == Path.join(Repository.root(), ".tmp")
  end

  test "repository root rejects relative runtime overrides" do
    previous = Application.get_env(:stateagent, :repository_root)
    on_exit(fn -> restore_repository_root(previous) end)
    Application.put_env(:stateagent, :repository_root, "relative/root")

    assert_raise ArgumentError, ~r/must be an absolute path/, &Repository.root/0
  end

  test "new unprojected sessions get exact, distinct repository-local directories", %{
    id: id,
    path: path
  } do
    other_id = "workspace-test-#{Ecto.UUID.generate()}"
    other_path = Path.join(Repository.temporary_root(), other_id)
    on_exit(fn -> File.rm_rf!(other_path) end)

    assert {:ok, %Workspace{kind: :temporary, path: ^path}} = Workspaces.resolve_new(id)
    assert File.dir?(path)
    assert {:ok, %Workspace{path: ^other_path}} = Workspaces.resolve_new(other_id)
    refute path == other_path

    assert [%Event{type: "workspace.resolved", payload: payload}] = Events.list_session(id)

    assert payload == %{
             "schema_version" => 1,
             "kind" => "temporary",
             "path" => path,
             "project_id" => nil
           }
  end

  test "preview derives the exact target without creating a directory or emitting", %{
    id: id,
    path: path
  } do
    assert {:ok, %Workspace{kind: :temporary, path: ^path} = target} =
             Workspaces.preview_new(id)

    refute File.exists?(path)
    assert Events.list_session(id) == []

    assert {:ok, ^target} = Workspaces.resolve_prepared_new(id, target)
    assert File.dir?(path)
    assert [%Event{type: "workspace.resolved"}] = Events.list_session(id)
  end

  test "concurrent unprojected sessions atomically receive their exact retained directories" do
    ids = for _index <- 1..8, do: "workspace-concurrent-#{Ecto.UUID.generate()}"
    paths = Enum.map(ids, &Path.join(Repository.temporary_root(), &1))
    on_exit(fn -> Enum.each(paths, &File.rm_rf!/1) end)

    results =
      ids
      |> Task.async_stream(&Workspaces.resolve_new/1, timeout: :infinity)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.map(results, fn {:ok, workspace} -> workspace.session_id end) == ids
    assert Enum.map(results, fn {:ok, workspace} -> workspace.path end) == paths
    assert Enum.all?(paths, &File.dir?/1)
    assert MapSet.size(MapSet.new(paths)) == length(ids)
  end

  test "temporary root rejects a symlink that escapes the canonical repository root" do
    previous = Application.get_env(:stateagent, :repository_root)
    base = Path.join(System.tmp_dir!(), "stateagent-root-boundary-#{Ecto.UUID.generate()}")
    repository = Path.join(base, "repository")
    outside = Path.join(base, "outside")
    File.mkdir_p!(repository)
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(repository, ".tmp"))

    on_exit(fn ->
      restore_repository_root(previous)
      File.rm_rf!(base)
    end)

    Application.put_env(:stateagent, :repository_root, repository)
    session_id = "workspace-root-escape-#{Ecto.UUID.generate()}"

    assert {:error, %Error{code: :temporary_root_unavailable}} =
             Workspaces.resolve_new(session_id)

    refute File.exists?(Path.join(outside, session_id))

    assert List.last(Events.list_session(session_id)).payload["code"] ==
             "temporary_root_unavailable"
  end

  test "unsafe IDs fail structurally and emit a harness-owned failure" do
    session_id = "../escape"

    assert {:error, %Error{code: :unsafe_session_id}} = Workspaces.resolve_new(session_id)

    assert [%Event{type: "workspace.failed", payload: payload, provenance: provenance}] =
             Events.list_session(session_id)

    assert payload["code"] == "unsafe_session_id"
    assert provenance["actor"] == %{"type" => "harness", "id" => "workspace-resolver"}
  end

  test "a pre-existing directory is a collision for a new session", %{id: id, path: path} do
    File.mkdir_p!(path)

    assert {:error, %Error{code: :workspace_collision, details: %{path: ^path}}} =
             Workspaces.resolve_new(id)

    assert List.last(Events.list_session(id)).payload["code"] == "workspace_collision"
  end

  test "event-verified restoration reuses the exact temporary directory", %{id: id, path: path} do
    assert {:ok, original} = Workspaces.resolve_new(id)
    events = Events.list_session(id)

    assert {:ok, %Workspace{} = restored} = Workspaces.resolve_restoration(id, events)
    assert restored == original
    assert File.dir?(path)

    assert Enum.map(Events.list_session(id), & &1.type) == [
             "workspace.resolved",
             "workspace.resolved"
           ]

    # Resolution and restoration never implement retention policy by deleting
    # session data. Only this test's on_exit callback owns cleanup.
    assert File.dir?(path)
  end

  test "restoration rejects missing directories", %{id: id, path: path} do
    event = resolved_event(id, "temporary", path, nil)

    assert {:error, %Error{code: :restored_workspace_unavailable}} =
             Workspaces.resolve_restoration(id, [event])
  end

  test "restoration rejects unverified, cross-session, and forged temporary paths", %{
    id: id
  } do
    assert {:error, %Error{code: :workspace_event_missing}} =
             Workspaces.resolve_restoration(id, [])

    cross_session = resolved_event("another-session", "temporary", "/tmp/another", nil)

    assert {:error, %Error{code: :workspace_session_mismatch}} =
             Workspaces.resolve_restoration(id, [cross_session])

    forged = resolved_event(id, "temporary", System.tmp_dir!(), nil)

    assert {:error, %Error{code: :workspace_path_mismatch}} =
             Workspaces.resolve_restoration(id, [forged])
  end

  test "project selection reloads ids and revalidates the current folder", %{id: id} do
    root = Path.join(System.tmp_dir!(), "stateagent-workspace-project-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, project} = Projects.create_project(%{name: "Workspace", folder_path: root})
    canonical_root = project.folder_path

    assert {:ok, %Workspace{kind: :project, path: ^canonical_root, project_id: project_id}} =
             Workspaces.resolve_new(id, project.id)

    assert project_id == project.id
    File.rmdir!(root)

    assert {:error, %Error{code: :project_unavailable}} =
             Workspaces.resolve_new("#{id}-missing", project)
  end

  test "missing project ids return resolver errors instead of Repo exceptions", %{id: id} do
    assert {:error, %Error{code: :project_not_found, details: %{project_id: -1}}} =
             Workspaces.resolve_new(id, -1)
  end

  test "project restoration detects a changed durable workspace", %{id: id} do
    root = Path.join(System.tmp_dir!(), "stateagent-workspace-project-#{Ecto.UUID.generate()}")
    other = "#{root}-other"
    File.mkdir_p!(root)
    File.mkdir_p!(other)

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(other)
    end)

    {:ok, project} = Projects.create_project(%{name: "Workspace", folder_path: root})
    event = resolved_event(id, "project", other, project.id)

    assert {:error, %Error{code: :workspace_path_mismatch}} =
             Workspaces.resolve_restoration(id, [event])
  end

  test "fold is pure, ignores unrelated/malformed events, and selects the latest resolution" do
    first = resolved_event("session", "temporary", "/first", nil)
    malformed = resolved_event("session", "invalid", "/bad", nil)
    second = resolved_event("session", "project", "/second", 42)

    assert {:ok,
            %Workspace{session_id: "session", kind: :project, path: "/second", project_id: 42}} =
             Workspaces.fold([first, malformed, %Event{type: "error"}, second])

    assert {:error, %Error{code: :workspace_event_missing}} = Workspaces.fold([])
  end

  defp resolved_event(session_id, kind, path, project_id) do
    %Event{
      session_id: session_id,
      type: "workspace.resolved",
      payload: %{
        "schema_version" => 1,
        "kind" => kind,
        "path" => path,
        "project_id" => project_id
      }
    }
  end

  defp restore_repository_root(nil), do: Application.delete_env(:stateagent, :repository_root)

  defp restore_repository_root(value),
    do: Application.put_env(:stateagent, :repository_root, value)
end
