defmodule Stateagent.ProviderProbe.Artifact do
  @moduledoc "Deterministic, version-labelled staging artifacts for provider probes."

  @spec write(map(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def write(%{"provider" => provider, "version" => version} = artifact, root) do
    directory = Path.join(root, safe_segment(provider))
    path = Path.join(directory, safe_segment(version || "unknown") <> ".json")

    with :ok <- File.mkdir_p(directory),
         encoded <- encode!(artifact),
         :ok <- atomic_write(path, encoded) do
      {:ok, path}
    end
  end

  @spec encode!(term()) :: binary()
  def encode!(value),
    do:
      value
      |> ordered()
      |> Jason.encode_to_iodata!(pretty: true)
      |> IO.iodata_to_binary()
      |> Kernel.<>("\n")

  defp ordered(value) when is_map(value) and not is_struct(value) do
    value
    |> Enum.map(fn {key, nested} -> {to_string(key), ordered(nested)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp ordered(value) when is_list(value), do: Enum.map(value, &ordered/1)
  defp ordered(value), do: value

  defp atomic_write(path, contents) do
    temporary = path <> ".tmp-#{System.unique_integer([:positive, :monotonic])}"

    try do
      case File.write(temporary, contents, [:binary]) do
        :ok -> File.rename(temporary, path)
        {:error, _reason} = error -> error
      end
    after
      File.rm(temporary)
    end
  end

  defp safe_segment(nil), do: "unknown"

  defp safe_segment(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.replace(~r/[^a-zA-Z0-9._-]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "unknown"
      segment -> String.slice(segment, 0, 120)
    end
  end
end
