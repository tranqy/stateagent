defmodule Stateagent.Projects.DirectoryBrowser do
  @moduledoc """
  Builds directory-only browse pages confined to canonical, explicit roots.

  Deployments may set `:stateagent, :project_browse_roots` to a list of
  `{label, path}` pairs. Callers and tests may inject the same shape through
  the `:roots` option. Every navigation is canonicalized again before it is
  authorized, so traversal and symlinks cannot escape a root.
  """

  alias Stateagent.{Projects, Repository}

  @type root :: %{id: String.t(), label: String.t(), path: String.t()}
  @type page :: %{
          roots: [root()],
          root: root(),
          path: String.t(),
          parent: String.t() | nil,
          breadcrumbs: [map()],
          entries: [map()],
          filter: String.t()
        }

  @spec roots(keyword()) :: [root()]
  def roots(opts \\ []) do
    opts
    |> Keyword.get_lazy(:roots, fn ->
      Application.get_env(:stateagent, :project_browse_roots, default_roots())
    end)
    |> normalize_roots()
  end

  @spec browse(term(), keyword()) :: {:ok, page()} | {:error, map()}
  def browse(path, opts \\ []) do
    roots = roots(opts)

    with {:roots, [_ | _]} <- {:roots, roots},
         {:path, requested} when requested != :invalid <- {:path, requested_path(path, roots)},
         {:ok, canonical} <- canonicalize(requested),
         {:ok, root} <- containing_root(canonical, roots),
         {:ok, names} <- list_directory(canonical) do
      filter = normalize_filter(Keyword.get(opts, :filter, ""))

      {:ok,
       %{
         roots: roots,
         root: root,
         path: canonical,
         parent: parent(canonical, root.path),
         breadcrumbs: breadcrumbs(canonical, root),
         entries: entries(names, canonical, root, filter),
         filter: filter
       }}
    else
      {:roots, []} -> error(:no_roots, "No accessible browse roots are configured.")
      {:path, :invalid} -> error(:malformed_path, "The requested directory is malformed.")
      {:error, %{code: _code} = browser_error} -> {:error, browser_error}
      {:error, reason} -> canonical_error(reason)
    end
  end

  defp default_roots do
    [
      {"Stateagent repository", Repository.root()},
      {"Home", System.user_home()},
      {"Mounted volumes", "/Volumes"}
    ]
  end

  defp normalize_roots(configured) when is_list(configured) do
    configured
    |> Enum.reduce([], fn
      {label, path}, acc when is_binary(label) and label != "" and is_binary(path) ->
        case Projects.canonical_directory(path) do
          {:ok, canonical} ->
            if Enum.any?(acc, &(&1.path == canonical)) do
              acc
            else
              acc ++ [%{id: root_id(canonical), label: label, path: canonical}]
            end

          {:error, _reason} ->
            acc
        end

      _malformed, acc ->
        acc
    end)
  end

  defp normalize_roots(_configured), do: []

  defp root_id(path) do
    digest = :crypto.hash(:sha256, path) |> Base.url_encode64(padding: false)
    "root-" <> binary_part(digest, 0, 12)
  end

  defp requested_path(nil, [root | _roots]), do: root.path
  defp requested_path("", [root | _roots]), do: root.path

  defp requested_path(path, _roots) when is_binary(path) do
    if String.contains?(path, <<0>>), do: :invalid, else: path
  end

  defp requested_path(_path, _roots), do: :invalid

  defp canonicalize(path) when is_binary(path) do
    if Path.type(path) == :absolute,
      do: Projects.canonical_directory(path),
      else: error(:malformed_path, "The requested directory must be absolute.")
  end

  defp canonicalize(_path), do: error(:malformed_path, "The requested directory is malformed.")

  defp containing_root(path, roots) do
    roots
    |> Enum.filter(&within?(path, &1.path))
    |> Enum.max_by(&length(Path.split(&1.path)), fn -> nil end)
    |> case do
      nil -> error(:outside_roots, "That directory is outside the configured browse roots.")
      root -> {:ok, root}
    end
  end

  defp within?(path, root) do
    relative = Path.relative_to(path, root)
    relative == "." or (Path.type(relative) == :relative and hd(Path.split(relative)) != "..")
  end

  defp list_directory(path) do
    case File.ls(path) do
      {:ok, names} -> {:ok, names}
      {:error, reason} -> canonical_error(reason)
    end
  end

  defp entries(names, current, root, filter) do
    names
    |> Enum.reject(&(&1 in [".", ".."]))
    |> Enum.filter(&(filter == "" or String.contains?(String.downcase(&1), filter)))
    |> Enum.reduce([], fn name, acc ->
      candidate = Path.join(current, name)

      with {:ok, canonical} <- Projects.canonical_directory(candidate),
           true <- within?(canonical, root.path) do
        [%{id: entry_id(candidate), name: name, path: canonical} | acc]
      else
        _unsafe_or_not_directory -> acc
      end
    end)
    |> Enum.sort_by(fn entry -> {String.downcase(entry.name), entry.name} end)
  end

  defp entry_id(path) do
    digest = :crypto.hash(:sha256, path) |> Base.url_encode64(padding: false)
    "directory-" <> binary_part(digest, 0, 12)
  end

  defp normalize_filter(filter) when is_binary(filter) do
    filter |> String.trim() |> String.downcase() |> String.slice(0, 100)
  end

  defp normalize_filter(_filter), do: ""

  defp parent(path, path), do: nil
  defp parent(path, _root), do: Path.dirname(path)

  defp breadcrumbs(path, root) do
    relative = Path.relative_to(path, root.path)

    components =
      if relative == ".", do: [], else: Path.split(relative)

    root_crumb = %{id: "breadcrumb-root", label: root.label, path: root.path}

    {crumbs, _path} =
      Enum.map_reduce(components, root.path, fn component, accumulated ->
        crumb_path = Path.join(accumulated, component)
        {%{id: entry_id(crumb_path), label: component, path: crumb_path}, crumb_path}
      end)

    [root_crumb | crumbs]
  end

  defp canonical_error(:nonexistent), do: error(:nonexistent, "That directory no longer exists.")
  defp canonical_error(:not_directory), do: error(:not_directory, "That path is not a directory.")

  defp canonical_error(:inaccessible),
    do: error(:inaccessible, "That directory is not accessible.")

  defp canonical_error(:relative),
    do: error(:malformed_path, "The requested directory must be absolute.")

  defp canonical_error(:invalid),
    do: error(:malformed_path, "The requested directory is malformed.")

  defp canonical_error(_reason), do: error(:filesystem, "The directory could not be opened.")

  defp error(code, message), do: {:error, %{code: code, message: message}}
end
