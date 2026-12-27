defmodule Stateagent.Tools.ListDir do
  @moduledoc "Lists a workspace directory, one entry per line, trailing slash on dirs."

  @behaviour Stateagent.Tool

  alias Stateagent.Tools.Containment

  @impl true
  def name, do: "list_dir"

  @impl true
  def description do
    "List the entries of a directory inside the session workspace, one per line. " <>
      "Directories have a trailing slash."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Path of the directory to list, relative to the session workspace"
        }
      },
      "required" => ["path"]
    }
  end

  @impl true
  def requires_approval?, do: false

  @impl true
  def run(%{"path" => path}, context) do
    with {:ok, path} <- Containment.resolve(path, context) do
      case File.ls(path) do
        {:ok, []} ->
          {:ok, "(empty directory)"}

        {:ok, entries} ->
          listing =
            entries
            |> Enum.sort()
            |> Enum.map_join("\n", fn entry ->
              if directory?(Path.join(path, entry)), do: entry <> "/", else: entry
            end)

          {:ok, listing}

        {:error, reason} ->
          {:error, "could not list #{path}: #{:file.format_error(reason)}"}
      end
    end
  end

  def run(_input, _context) do
    {:error, "invalid input for tool list_dir: required field missing"}
  end

  # lstat, not File.dir?/1: a link must not reveal what it points at.
  defp directory?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
end
