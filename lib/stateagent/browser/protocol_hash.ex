defmodule Stateagent.Browser.ProtocolHash do
  @moduledoc """
  Deterministic protocol-v1 hashing for a deliberately restricted JSON subset.

  Hashable values use string-keyed objects, arrays, UTF-8 strings, booleans, null,
  and integers within JavaScript's safe range. Floats are forbidden. Strings are
  hashed as supplied without Unicode normalization. Object keys are ordered by
  their UTF-8 bytes and encoded as compact JSON before SHA-256.
  This is not a claim of RFC 8785 or general JSON canonicalization.
  """

  @max_safe_integer 9_007_199_254_740_991
  @max_depth 16

  def hash(value) do
    with {:ok, encoded} <- encode(value, 0) do
      {:ok, encoded |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)}
    end
  end

  def canonical_bytes(value), do: encode(value, 0)

  defp encode(_value, depth) when depth > @max_depth, do: error("hash value exceeds depth limit")

  defp encode(map, depth) when is_map(map) do
    if Enum.all?(Map.keys(map), &(is_binary(&1) and String.valid?(&1))) do
      map
      |> Enum.sort_by(fn {key, _} -> key end)
      |> Enum.reduce_while({:ok, []}, fn {key, value}, {:ok, entries} ->
        case encode(value, depth + 1) do
          {:ok, encoded} -> {:cont, {:ok, [Jason.encode!(key) <> ":" <> encoded | entries]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, reversed} -> {:ok, "{" <> (reversed |> Enum.reverse() |> Enum.join(",")) <> "}"}
        error -> error
      end
    else
      error("hash objects require valid UTF-8 string keys")
    end
  end

  defp encode(list, depth) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, values} ->
      case encode(value, depth + 1) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | values]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, "[" <> (reversed |> Enum.reverse() |> Enum.join(",")) <> "]"}
      error -> error
    end
  end

  defp encode(value, _depth) when is_integer(value) and abs(value) <= @max_safe_integer,
    do: {:ok, Integer.to_string(value)}

  defp encode(value, _depth) when is_integer(value),
    do: error("integer exceeds JavaScript safe range")

  defp encode(value, _depth) when is_float(value),
    do: error("floats are not hashable in protocol v1")

  defp encode(value, _depth) when is_binary(value) do
    if String.valid?(value),
      do: {:ok, Jason.encode!(value)},
      else: error("strings must be valid UTF-8")
  end

  defp encode(value, _depth) when is_boolean(value) or is_nil(value),
    do: {:ok, Jason.encode!(value)}

  defp encode(_, _), do: error("unsupported protocol-hash value")

  defp error(message), do: {:error, %{code: :unsupported_hash_value, message: message}}
end
