defmodule Stateagent.Projects.Path do
  @moduledoc false

  @max_symlinks 40

  @spec canonical_directory(term()) :: {:ok, String.t()} | {:error, atom()}
  def canonical_directory(path) when is_binary(path) do
    cond do
      path == "" ->
        {:error, :required}

      Path.type(path) != :absolute ->
        {:error, :relative}

      true ->
        path
        |> Path.expand()
        |> resolve_symlinks(0)
        |> validate_directory()
    end
  end

  def canonical_directory(_path), do: {:error, :invalid}

  defp resolve_symlinks(path, count) when count <= @max_symlinks do
    [root | components] = Path.split(path)
    resolve_components(components, root, count)
  end

  defp resolve_symlinks(_path, _count), do: {:error, :too_many_symlinks}

  defp resolve_components([], resolved, _count), do: {:ok, resolved}

  defp resolve_components([component | rest], resolved, count) do
    candidate = Path.join(resolved, component)

    case File.read_link(candidate) do
      {:ok, target} ->
        target =
          if Path.type(target) == :absolute,
            do: target,
            else: Path.expand(target, resolved)

        [target | rest]
        |> Path.join()
        |> Path.expand()
        |> resolve_symlinks(count + 1)

      {:error, :einval} ->
        resolve_components(rest, candidate, count)

      {:error, :enoent} ->
        {:error, :nonexistent}

      {:error, :enotdir} ->
        {:error, :not_directory}

      {:error, reason} when reason in [:eacces, :eperm] ->
        {:error, :inaccessible}

      {:error, _reason} ->
        {:error, :filesystem}
    end
  end

  defp validate_directory({:error, reason}), do: {:error, reason}

  defp validate_directory({:ok, path}) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory}} -> validate_access(path)
      {:ok, _stat} -> {:error, :not_directory}
      {:error, :enoent} -> {:error, :nonexistent}
      {:error, reason} when reason in [:eacces, :eperm] -> {:error, :inaccessible}
      {:error, _reason} -> {:error, :filesystem}
    end
  end

  defp validate_access(path) do
    case File.ls(path) do
      {:ok, _entries} -> {:ok, path}
      {:error, reason} when reason in [:eacces, :eperm] -> {:error, :inaccessible}
      {:error, :enoent} -> {:error, :nonexistent}
      {:error, _reason} -> {:error, :filesystem}
    end
  end
end
