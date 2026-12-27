defmodule Stateagent.ProjectsTest do
  use Stateagent.DataCase

  alias Stateagent.Projects
  alias Stateagent.Projects.Project

  setup do
    root = Path.join(System.tmp_dir!(), "stateagent-projects-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, canonical_root} = Projects.canonical_directory(root)
    %{root: canonical_root}
  end

  describe "projects" do
    test "valid directories persist, list, update, and delete", %{root: root} do
      folder = Path.join(root, "workspace")
      File.mkdir!(folder)

      assert {:ok, %Project{} = project} =
               Projects.create_project(%{name: " Demo ", folder_path: folder})

      assert project.name == "Demo"
      assert project.folder_path == folder
      assert Projects.get_project!(project.id) == project
      assert Projects.list_projects() == [project]

      assert {:ok, updated} = Projects.update_project(project, %{name: "Renamed"})
      assert updated.name == "Renamed"
      assert {:ok, %Project{}} = Projects.delete_project(updated)
      assert Projects.list_projects() == []
    end

    test "stores symlink-resolved canonical identity", %{root: root} do
      folder = Path.join(root, "actual")
      link = Path.join(root, "linked")
      File.mkdir!(folder)
      File.ln_s!(folder, link)

      assert {:ok, project} =
               Projects.create_project(%{name: "Linked", folder_path: link})

      assert project.folder_path == folder
      assert {:ok, ^folder} = Projects.canonical_directory(link)
    end

    test "rejects relative, nonexistent, and file paths", %{root: root} do
      file = Path.join(root, "file.txt")
      File.write!(file, "not a directory")

      assert {:error, relative} =
               Projects.create_project(%{name: "Relative", folder_path: "relative/path"})

      assert "must be an absolute path" in errors_on(relative).folder_path

      assert {:error, nonexistent} =
               Projects.create_project(%{
                 name: "Missing",
                 folder_path: Path.join(root, "missing")
               })

      assert "does not exist" in errors_on(nonexistent).folder_path

      assert {:error, not_directory} =
               Projects.create_project(%{name: "File", folder_path: file})

      assert "must point to a directory" in errors_on(not_directory).folder_path
    end

    test "rejects inaccessible directories", %{root: root} do
      folder = Path.join(root, "private")
      File.mkdir!(folder)
      File.chmod!(folder, 0o000)
      on_exit(fn -> File.chmod(folder, 0o700) end)

      assert {:error, changeset} =
               Projects.create_project(%{name: "Private", folder_path: folder})

      assert "is not accessible" in errors_on(changeset).folder_path
    end

    test "rejects duplicate canonical paths, including symlink aliases", %{root: root} do
      folder = Path.join(root, "workspace")
      link = Path.join(root, "alias")
      File.mkdir!(folder)
      File.ln_s!(folder, link)

      assert {:ok, _project} =
               Projects.create_project(%{name: "Original", folder_path: folder})

      assert {:error, changeset} =
               Projects.create_project(%{name: "Alias", folder_path: link})

      assert "has already been taken" in errors_on(changeset).folder_path
    end

    test "database uniqueness protects duplicate inserts", %{root: root} do
      folder = Path.join(root, "workspace")
      File.mkdir!(folder)

      assert {:ok, _project} =
               Projects.create_project(%{name: "First", folder_path: folder})

      duplicate_changeset = Project.changeset(%Project{}, %{name: "Second", folder_path: folder})

      assert {:error, changeset} = Repo.insert(duplicate_changeset)
      assert "has already been taken" in errors_on(changeset).folder_path
    end

    test "change_project returns a validating changeset", %{root: root} do
      changeset = Projects.change_project(%Project{}, %{name: "Demo", folder_path: root})

      assert changeset.valid?
      assert get_change(changeset, :folder_path) == root
    end
  end
end
