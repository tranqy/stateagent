defmodule Stateagent.Tools.Containment do
  @moduledoc """
  Sandbox boundary for tools whose input names a filesystem path.

  Fails closed: the requested path must be relative and must resolve —
  lexically, before any file access — to a location inside the session
  workspace root. Absolute paths, `..` escapes, and home-relative (`~`)
  paths that expand outside the root are all rejected as sandbox violations.

  Symlinks are rejected in every component below the root, including the last
  one, wherever they point. The check runs before the caller opens the path,
  so a process that swaps a component for a link in between can still win that
  race; the boundary holds against what is in the workspace, not against
  something changing it at the same moment.
  """

  @spec resolve(term(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def resolve(path, context) when is_binary(path) do
    root = context |> Keyword.fetch!(:workspace) |> Map.fetch!(:path) |> Path.expand()

    if Path.type(path) == :relative do
      expanded = Path.expand(path, root)

      if contained?(expanded, root) do
        reject_symlinks(expanded, root, path)
      else
        {:error, "path #{inspect(path)} escapes the workspace sandbox"}
      end
    else
      {:error, "path #{inspect(path)} must be relative to the workspace"}
    end
  end

  def resolve(path, _context), do: {:error, "path must be a string, got: #{inspect(path)}"}

  # The root itself may sit behind a symlink (macOS /tmp does); only what the
  # tool input names is checked.
  defp reject_symlinks(root, root, _path), do: {:ok, root}

  defp reject_symlinks(expanded, root, path) do
    expanded
    |> Path.relative_to(root)
    |> Path.split()
    |> Enum.scan(root, &Path.join(&2, &1))
    |> Enum.find_value({:ok, expanded}, fn component ->
      case File.lstat(component) do
        {:ok, %File.Stat{type: :symlink}} ->
          {:error, "path #{inspect(path)} goes through a symlink, which is not allowed"}

        {:ok, _stat} ->
          nil

        # Nothing there to follow; the caller reports the missing path.
        {:error, reason} when reason in [:enoent, :enotdir] ->
          {:ok, expanded}

        {:error, reason} ->
          {:error, "could not check path #{inspect(path)}: #{:file.format_error(reason)}"}
      end
    end)
  end

  defp contained?(expanded, root) do
    expanded == root or String.starts_with?(expanded, root <> "/")
  end
end
