defmodule Stateagent.Projects do
  @moduledoc "The durable Projects domain."

  import Ecto.Query, only: [from: 2]

  alias Stateagent.Projects.Path, as: ProjectPath
  alias Stateagent.Projects.Project
  alias Stateagent.Repo

  @doc "Lists projects in stable name/id order."
  def list_projects do
    Repo.all(from project in Project, order_by: [asc: project.name, asc: project.id])
  end

  @doc "Gets a project by id, raising when it does not exist."
  def get_project!(id), do: Repo.get!(Project, id)

  @doc "Gets a project by id, returning nil when it does not exist."
  def get_project(id), do: Repo.get(Project, id)

  @doc "Creates a project after canonicalizing and validating its folder."
  def create_project(attrs \\ %{}) do
    %Project{}
    |> Project.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Updates a project. A changed folder is canonicalized and validated."
  def update_project(%Project{} = project, attrs) do
    project
    |> Project.changeset(attrs)
    |> Repo.update()
  end

  @doc "Deletes a project."
  def delete_project(%Project{} = project), do: Repo.delete(project)

  @doc "Returns a project changeset for forms and validation."
  def change_project(%Project{} = project, attrs \\ %{}), do: Project.changeset(project, attrs)

  @doc "Resolves and validates an absolute directory path without persisting it."
  def canonical_directory(path), do: ProjectPath.canonical_directory(path)
end
