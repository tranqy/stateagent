defmodule Stateagent.Browser.Sensitive do
  @moduledoc "Conservative sensitive-key classification shared by protocol validation and evidence capture."

  @sensitive_tokens ~w(auth authentication authorization bearer cookie credential credentials password passwd private secret token)

  @doc "Recognizes snake, kebab, camel, prefix, and suffix variants of credential-bearing keys."
  def key?(key) when is_binary(key) do
    tokens =
      key
      |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
      |> String.downcase()
      |> String.split(~r/[^a-z0-9]+/, trim: true)

    compact = Enum.join(tokens)

    Enum.any?(tokens, &(&1 in @sensitive_tokens)) or adjacent?(tokens, "api", "key") or
      adjacent?(tokens, "pairing", "code") or adjacent?(tokens, "private", "key") or
      compact_prefix_or_suffix?(compact)
  end

  def key?(key) when is_atom(key), do: key |> Atom.to_string() |> key?()
  def key?(_), do: false

  defp adjacent?(tokens, left, right) do
    tokens
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(&(&1 == [left, right]))
  end

  defp compact_prefix_or_suffix?(compact) do
    Enum.any?((@sensitive_tokens -- ["auth"]) ++ ~w(apikey pairingcode privatekey), fn token ->
      String.starts_with?(compact, token) or String.ends_with?(compact, token)
    end)
  end
end
