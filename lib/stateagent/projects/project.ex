defmodule Stateagent.Projects.Project do
  @moduledoc "A durable, named execution context rooted at a canonical filesystem directory."

  use Ecto.Schema

  import Ecto.Changeset

  alias Stateagent.Projects.Path, as: ProjectPath

  @type t :: %__MODULE__{}

  schema "projects" do
    field :name, :string
    field :folder_path, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(project, attrs) do
    project
    |> cast(attrs, [:name, :folder_path])
    |> update_change(:name, fn
      name when is_binary(name) -> String.trim(name)
      name -> name
    end)
    |> validate_required([:name, :folder_path])
    |> validate_length(:name, min: 1, max: 255)
    |> canonicalize_folder_path()
    |> unique_constraint(:folder_path)
  end

  defp canonicalize_folder_path(changeset) do
    case fetch_change(changeset, :folder_path) do
      {:ok, path} ->
        case ProjectPath.canonical_directory(path) do
          {:ok, canonical_path} -> put_change(changeset, :folder_path, canonical_path)
          {:error, reason} -> add_error(changeset, :folder_path, path_error(reason))
        end

      :error ->
        changeset
    end
  end

  defp path_error(:required), do: "can't be blank"
  defp path_error(:relative), do: "must be an absolute path"
  defp path_error(:nonexistent), do: "does not exist"
  defp path_error(:not_directory), do: "must point to a directory"
  defp path_error(:inaccessible), do: "is not accessible"
  defp path_error(:too_many_symlinks), do: "contains too many symbolic links"
  defp path_error(:invalid), do: "must be a path string"
  defp path_error(:filesystem), do: "could not be accessed"
end
