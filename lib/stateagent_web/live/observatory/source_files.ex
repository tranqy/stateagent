defmodule StateagentWeb.Observatory.SourceFiles do
  @moduledoc """
  Strictly-whitelisted read access to this project's own source, for the
  Observatory source viewer.

  A path is served only when *all* of these hold:

    * it resolves (via `Path.expand/2` against the project root, which
      collapses any `..` traversal) to a path under `lib/`;
    * its extension is one of `.ex`, `.exs`, `.heex`;
    * every directory on the way down is a real directory and the file is
      a regular file — symlinks anywhere in the path are rejected, so a
      link inside `lib/` cannot escape the tree;
    * the file is at most 500 kB.

  Anything else is `{:error, reason}` and the viewer refuses it. This
  module only reads; there is no write path.
  """

  @allowed_extensions ~w(.ex .exs .heex)
  @max_bytes 500_000

  @doc "Maximum servable file size in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Fetches a whitelisted source file by its root-relative path (a string or
  the router's wildcard segments).

  Returns `{:ok, %{path: relative_path, lines: [line]}}` or
  `{:error, :forbidden | :not_found | :too_large}`.

  `opts` supports `:root` to override the project root (tests only).
  """
  @spec fetch([String.t()] | String.t(), keyword()) ::
          {:ok, %{path: String.t(), lines: [String.t()]}}
          | {:error, :forbidden | :not_found | :too_large}
  def fetch(path, opts \\ [])
  def fetch([], _opts), do: {:error, :not_found}
  def fetch(segments, opts) when is_list(segments), do: segments |> Path.join() |> fetch(opts)
  def fetch("", _opts), do: {:error, :not_found}

  def fetch(relative, opts) when is_binary(relative) do
    root = Keyword.get_lazy(opts, :root, &File.cwd!/0)
    abs = Path.expand(relative, root)
    rel = Path.relative_to(abs, root)

    cond do
      not String.starts_with?(rel, "lib/") -> {:error, :forbidden}
      Path.extname(rel) not in @allowed_extensions -> {:error, :forbidden}
      true -> read_checked(root, rel)
    end
  end

  defp read_checked(root, rel) do
    with :ok <- check_lstat(root, rel) do
      case File.read(Path.join(root, rel)) do
        {:ok, code} ->
          {:ok, %{path: rel, lines: code |> String.trim_trailing("\n") |> String.split("\n")}}

        {:error, _reason} ->
          {:error, :not_found}
      end
    end
  end

  # Walk every component with lstat (which does NOT follow links): each
  # intermediate must be a plain directory and the leaf a plain, small
  # enough regular file. This is what blocks symlink escapes out of lib/.
  defp check_lstat(root, rel) do
    {dirs, [_file]} = rel |> Path.split() |> Enum.split(-1)

    dirs_ok? =
      dirs
      |> Enum.scan(root, fn segment, acc -> Path.join(acc, segment) end)
      |> Enum.all?(fn dir ->
        match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir))
      end)

    if dirs_ok? do
      case File.lstat(Path.join(root, rel)) do
        {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes -> :ok
        {:ok, %File.Stat{type: :regular}} -> {:error, :too_large}
        _other -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end
end
