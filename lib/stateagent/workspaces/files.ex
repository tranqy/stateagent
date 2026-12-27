defmodule Stateagent.Workspaces.Files do
  @moduledoc """
  Bounded, path-only discovery inside an already-authorized workspace root.

  This boundary never reads file contents and never returns the absolute root.
  Callers remain responsible for deriving `root` from trusted server-side state.
  """

  alias Stateagent.Projects

  @result_limit 20
  @entry_limit 10_000
  @depth_limit 20
  @query_limit 100

  @excluded MapSet.new(
              ~w(.git .hg .svn .elixir_ls .lexical deps _build node_modules vendor tmp log cover)
            )

  @type result :: %{
          paths: [String.t()],
          truncated?: boolean(),
          examined: non_neg_integer()
        }

  @spec search(String.t(), String.t(), keyword()) :: {:ok, result()} | {:error, atom()}
  def search(root, query, opts \\ [])

  def search(root, query, opts) when is_binary(root) and is_binary(query) do
    with :ok <- validate_query(query),
         {:ok, canonical_root} <- Projects.canonical_directory(root) do
      browse? = Keyword.get(opts, :browse?, false)
      walk(canonical_root, query, browse?)
    else
      {:error, reason} when reason in [:required, :relative, :nonexistent, :not_directory] ->
        {:error, :unavailable}

      {:error, reason}
      when reason in [:inaccessible, :too_many_symlinks, :invalid, :filesystem] ->
        {:error, :unavailable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def search(_root, _query, _opts), do: {:error, :invalid_query}

  defp validate_query(query) do
    cond do
      byte_size(query) > @query_limit -> {:error, :query_too_long}
      not String.valid?(query) -> {:error, :invalid_query}
      String.contains?(query, <<0>>) -> {:error, :invalid_query}
      Path.type(query) == :absolute -> {:error, :invalid_query}
      Enum.any?(Path.split(query), &(&1 == "..")) -> {:error, :invalid_query}
      true -> :ok
    end
  end

  defp walk(root, query, browse?) do
    state = %{examined: 0, truncated?: false, files: []}
    state = walk_directory(root, root, 0, state)

    paths =
      state.files
      |> rank(query, browse?)
      |> Enum.take(@result_limit)

    {:ok, %{paths: paths, truncated?: state.truncated?, examined: state.examined}}
  end

  defp walk_directory(_root, _directory, _depth, %{examined: count} = state)
       when count >= @entry_limit,
       do: %{state | truncated?: true}

  defp walk_directory(_root, _directory, depth, state) when depth >= @depth_limit,
    do: %{state | truncated?: true}

  defp walk_directory(root, directory, depth, state) do
    with {:ok, canonical_directory} <- Projects.canonical_directory(directory),
         true <- canonical_directory == directory,
         true <- directory == root or contained?(root, directory),
         {:ok, entries} <- File.ls(directory) do
      entries
      |> Enum.filter(&String.valid?/1)
      |> Enum.sort_by(&{String.downcase(&1), &1})
      |> Enum.reduce_while(state, fn entry, acc ->
        if acc.examined >= @entry_limit do
          {:halt, %{acc | truncated?: true}}
        else
          next = inspect_entry(root, directory, entry, depth, acc)
          {:cont, next}
        end
      end)
    else
      _unavailable_or_changed ->
        state
    end
  end

  defp inspect_entry(root, directory, entry, depth, state) do
    state = %{state | examined: state.examined + 1}

    if excluded?(entry) do
      state
    else
      absolute = Path.join(directory, entry)

      case File.lstat(absolute) do
        {:ok, %File.Stat{type: :directory}} ->
          if contained?(root, absolute),
            do: walk_directory(root, absolute, depth + 1, state),
            else: state

        {:ok, %File.Stat{type: :regular}} ->
          case recanonicalize_regular(root, absolute) do
            {:ok, relative} -> %{state | files: [relative | state.files]}
            :skip -> state
          end

        {:ok, _special_or_link} ->
          state

        {:error, _reason} ->
          state
      end
    end
  end

  defp excluded?(entry), do: String.starts_with?(entry, ".") or MapSet.member?(@excluded, entry)

  defp recanonicalize_regular(root, absolute) do
    with true <- contained?(root, absolute),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(absolute),
         true <- Bitwise.band(mode, 0o444) != 0 do
      {:ok, absolute |> Path.relative_to(root) |> slash_path()}
    else
      _changed_or_unavailable -> :skip
    end
  end

  defp contained?(root, candidate) do
    expanded = Path.expand(candidate)
    relative = Path.relative_to(expanded, root)

    expanded != root and Path.type(relative) == :relative and
      not Enum.any?(Path.split(relative), &(&1 == ".."))
  end

  defp slash_path(path), do: String.replace(path, "\\", "/")

  defp rank(paths, query, browse?) do
    normalized = String.downcase(query)

    paths
    |> Enum.filter(fn path ->
      browse? or byte_size(query) < 2 or path_matches?(path, normalized)
    end)
    |> Enum.sort_by(fn path ->
      downcase_path = String.downcase(path)
      basename = path |> Path.basename() |> String.downcase()

      class =
        cond do
          normalized == "" -> 0
          String.starts_with?(basename, normalized) -> 0
          String.contains?(basename, normalized) -> 1
          String.contains?(downcase_path, normalized) -> 2
          true -> 3
        end

      {class, downcase_path, path}
    end)
  end

  defp path_matches?(path, query) do
    String.contains?(String.downcase(Path.basename(path)), query) or
      String.contains?(String.downcase(path), query)
  end
end
