defmodule Stateagent.Redaction do
  @moduledoc """
  The one recursive, key-based secret-redaction implementation for evidence
  that reaches the durable event spine: once a secret value is emitted it is
  persisted forever, so every writer of external or tool evidence funnels
  through this module first.

  This module replaces four divergent matchers (probe evidence sanitization,
  selection payload redaction, delegation wire redaction, and discovery
  evidence dropping) with a single fail-closed classifier: keys are downcased,
  stripped to alphanumerics, and treated as sensitive when they contain any
  known secret fragment — the union of every matcher it replaces.

  Two policies:

  - `redact/1` (default): sensitive values are *replaced* with `"[REDACTED]"`,
    and adapter-private invocation selectors with `"[ADAPTER_PRIVATE]"`, so
    neither the value, its length, nor its shape can leak.
  - `redact/2` with `sensitive: :drop`: sensitive keys are *removed* entirely,
    for catalogs whose surviving entries must remain verbatim.

  Adapter-private keys (opaque invocation selectors) are only meaningful to
  the probe policy; under `sensitive: :drop` they are left untouched.
  """

  @redacted "[REDACTED]"
  @private "[ADAPTER_PRIVATE]"

  @secret_fragments ~w(
    authorization password passwd secret token apikey accesskey privatekey
    credential cookie
  )
  @exact_sensitive_keys ~w(auth headers header)
  @sensitive_suffixes ~w(header headers)
  @private_keys ~w(providervalue invocationvalue invocationargs adaptervalue)

  @untrusted_payload_types ~w(tool.result runner.raw)

  @doc """
  Recursively redacts secret-bearing keys in `value`.

  ## Options

    * `:sensitive` - `:replace` (default) replaces the value under a
      sensitive key with `"[REDACTED]"`; `:drop` removes the key entirely.
  """
  @spec redact(term(), keyword()) :: term()
  def redact(value, opts \\ []) do
    walk(value, Keyword.get(opts, :sensitive, :replace))
  end

  @doc """
  Redacts the payload of an event type that carries untrusted external
  content (`tool.result`, `runner.raw`) and passes every other payload
  through untouched. Event emitters call this immediately before
  `Stateagent.Events.emit/3,4` so secrets never reach the durable log.
  """
  @spec event_payload(String.t(), term()) :: term()
  def event_payload(type, payload) when type in @untrusted_payload_types, do: redact(payload)
  def event_payload(_type, payload), do: payload

  # Structs are opaque here (calendar types are not even Enumerable in recent
  # Elixir). Callers that need struct-field redaction expand them into plain
  # maps before calling redact — see Stateagent.Selections.encode/1.
  defp walk(value, policy) when is_map(value) and not is_struct(value) do
    Enum.reduce(value, %{}, fn {key, nested}, acc ->
      normalized = normalize(key)

      cond do
        sensitive_key?(normalized) && policy == :replace ->
          Map.put(acc, key, @redacted)

        sensitive_key?(normalized) && policy == :drop ->
          acc

        private_key?(normalized) && policy == :replace ->
          Map.put(acc, key, @private)

        true ->
          Map.put(acc, key, walk(nested, policy))
      end
    end)
  end

  defp walk(value, policy) when is_list(value), do: Enum.map(value, &walk(&1, policy))
  defp walk(value, policy) when is_tuple(value), do: value |> Tuple.to_list() |> walk(policy)
  defp walk(value, _policy), do: value

  defp normalize(key),
    do: key |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  defp sensitive_key?(normalized),
    do:
      normalized in @exact_sensitive_keys or
        String.ends_with?(normalized, @sensitive_suffixes) or
        Enum.any?(@secret_fragments, &String.contains?(normalized, &1))

  defp private_key?(normalized), do: normalized in @private_keys
end
