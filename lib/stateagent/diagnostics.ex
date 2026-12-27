defmodule Stateagent.Diagnostics do
  @moduledoc """
  Bounded, presentation-only diagnostics for untrusted failure terms.

  Raw failure evidence belongs on the event spine. This module deliberately
  projects only a small allowlist for terminal and flash presentation.
  """

  @fields [:code, :type, :tag, :correlation_id]
  @max_bytes 128
  @tuple_kinds [:error, :exit]

  @type safe_error :: %{
          optional(:code) => binary(),
          optional(:type) => binary(),
          optional(:tag) => binary(),
          optional(:correlation_id) => binary()
        }

  @doc "Returns a bounded allowlist projection of an arbitrary failure term."
  @spec safe_error(term()) :: safe_error()
  def safe_error(term) do
    term
    |> fields()
    |> Enum.reduce(%{}, fn {key, value}, safe ->
      case safe_scalar(value) do
        nil -> safe
        value -> Map.put(safe, key, value)
      end
    end)
  rescue
    _exception -> %{}
  catch
    _kind, _reason -> %{}
  end

  @doc "Formats an arbitrary failure without interpolating the original term."
  @spec format_error(term(), binary()) :: binary()
  def format_error(term, prefix \\ "operation failed") when is_binary(prefix) do
    safe = safe_error(term)

    # Map enumeration order is intentionally irrelevant; presentation order is fixed.
    details =
      for key <- @fields,
          value = Map.get(safe, key),
          is_binary(value),
          do: "#{key}=#{value}"

    case details do
      [] -> prefix
      details -> prefix <> " (" <> Enum.join(details, ", ") <> ")"
    end
  rescue
    _exception -> prefix
  catch
    _kind, _reason -> prefix
  end

  defp fields(term) when is_map(term) do
    Enum.flat_map(@fields, fn key ->
      case fetch_known(term, key) do
        {:ok, value} -> [{key, value}]
        :error -> []
      end
    end)
  end

  defp fields({kind, tag}) when kind in @tuple_kinds, do: [tag: tag]
  defp fields(_term), do: []

  defp fetch_known(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(map, Atom.to_string(key))
    end
  end

  defp safe_scalar(value) when is_atom(value), do: value |> Atom.to_string() |> scrub()
  defp safe_scalar(value) when is_integer(value), do: value |> Integer.to_string() |> scrub()
  defp safe_scalar(value) when is_binary(value), do: scrub(value)
  defp safe_scalar(_value), do: nil

  defp scrub(value) do
    if String.valid?(value) do
      value
      |> redact_authorization()
      |> redact_assignments()
      |> redact_url_userinfo()
      |> remove_url_suffixes()
      |> truncate_bytes(@max_bytes)
    end
  end

  defp redact_authorization(value) do
    Regex.replace(
      ~r/(?i)(authorization\s*[:=]\s*(?:bearer|basic)\s+)[^\s,;]+/u,
      value,
      "\\1[REDACTED]"
    )
  end

  defp redact_assignments(value) do
    Regex.replace(
      ~r/(?i)\b(api[-_]?key|access[-_]?token|token|password|passwd|secret|cookie|set-cookie)\b\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;]+)/u,
      value,
      "\\1=[REDACTED]"
    )
  end

  defp redact_url_userinfo(value) do
    Regex.replace(
      ~r/(?i)(\b[a-z][a-z0-9+.-]*:\/{1,2}|\/\/)[^\s\/@]+@/u,
      value,
      "\\1[REDACTED]@"
    )
  end

  defp remove_url_suffixes(value) do
    Regex.replace(
      ~r{([^\s?#]+)[?#][^\s]*}u,
      value,
      "\\1"
    )
  end

  defp truncate_bytes(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  defp truncate_bytes(value, max_bytes) do
    value
    |> binary_part(0, max_bytes)
    |> trim_invalid_tail()
  end

  defp trim_invalid_tail(value) do
    cond do
      String.valid?(value) -> value
      value == "" -> value
      true -> value |> binary_part(0, byte_size(value) - 1) |> trim_invalid_tail()
    end
  end
end
