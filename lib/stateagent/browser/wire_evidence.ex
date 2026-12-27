defmodule Stateagent.Browser.WireEvidence do
  @moduledoc "Producer-safe, bounded browser-host wire evidence sanitization."

  alias Stateagent.Browser.Sensitive

  @redacted "[REDACTED]"
  @max_depth 8
  @max_entries 64
  @max_string_bytes 4_096

  @type result :: %{value: term(), metadata: map()}

  @doc "Recursively redacts sensitive keys and bounds retained evidence."
  @spec sanitize(term()) :: result()
  def sanitize(value) do
    original = encoded_size(value)
    {sanitized, stats} = walk(value, 0, %{redacted: 0, truncated: 0})

    %{
      value: sanitized,
      metadata: %{
        "original_bytes" => original,
        "retained_bytes" => encoded_size(sanitized),
        "sha256" => digest(sanitized),
        "redacted_fields" => stats.redacted,
        "truncated_values" => stats.truncated,
        "bounded" => stats.truncated > 0,
        "redacted" => stats.redacted > 0
      }
    }
  end

  defp walk(_value, depth, stats) when depth >= @max_depth,
    do: {%{"truncated" => "depth_limit"}, bump(stats, :truncated)}

  defp walk(map, depth, stats) when is_map(map) do
    {entries, omitted} =
      map |> Enum.sort_by(fn {key, _} -> to_string(key) end) |> Enum.split(@max_entries)

    {result, stats} =
      Enum.reduce(entries, {%{}, stats}, fn {key, value}, {acc, current} ->
        key = to_string(key)

        cond do
          sensitive_key?(key) ->
            {Map.put(acc, key, @redacted), bump(current, :redacted)}

          key == "url" and is_binary(value) ->
            {url, next} = sanitize_url(value, current)
            {Map.put(acc, key, url), next}

          true ->
            {sanitized, next} = walk(value, depth + 1, current)
            {Map.put(acc, key, sanitized), next}
        end
      end)

    if omitted == [],
      do: {result, stats},
      else: {Map.put(result, "_truncated_entries", length(omitted)), bump(stats, :truncated)}
  end

  defp walk(list, depth, stats) when is_list(list) do
    {values, omitted} = Enum.split(list, @max_entries)
    {values, stats} = Enum.map_reduce(values, stats, &walk(&1, depth + 1, &2))

    if omitted == [],
      do: {values, stats},
      else: {values ++ [%{"truncated_entries" => length(omitted)}], bump(stats, :truncated)}
  end

  defp walk(value, _depth, stats)
       when is_binary(value) and byte_size(value) > @max_string_bytes do
    prefix = value |> binary_part(0, @max_string_bytes) |> drop_partial_character()

    {%{"truncated_string" => prefix, "original_bytes" => byte_size(value)},
     bump(stats, :truncated)}
  end

  defp walk(value, _depth, stats)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: {value, stats}

  defp walk(_value, _depth, stats),
    do: {%{"truncated" => "non_json_value"}, bump(stats, :truncated)}

  # A byte cut can split a multibyte character, and JSON cannot carry the rest.
  defp drop_partial_character(prefix) do
    case :unicode.characters_to_binary(prefix) do
      {_incomplete_or_error, valid, _rest} -> valid
      valid -> valid
    end
  end

  defp sensitive_key?(key) do
    Sensitive.key?(key)
  end

  defp sanitize_url(value, stats) do
    case URI.new(value) do
      {:ok, %URI{} = uri}
      when not is_nil(uri.query) or not is_nil(uri.userinfo) or not is_nil(uri.fragment) ->
        query =
          if uri.query do
            uri.query
            |> URI.query_decoder()
            |> Enum.map(fn {key, _value} -> {key, @redacted} end)
            |> URI.encode_query()
          end

        sanitized = %{uri | userinfo: nil, query: query, fragment: nil} |> URI.to_string()
        {sanitized, bump(stats, :redacted)}

      _ ->
        {value, stats}
    end
  rescue
    ArgumentError -> {@redacted, bump(stats, :redacted)}
  end

  defp encoded_size(value) do
    case Jason.encode(value) do
      {:ok, json} -> byte_size(json)
      _ -> nil
    end
  end

  defp digest(value),
    do:
      value
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

  defp bump(stats, key), do: Map.update!(stats, key, &(&1 + 1))
end
