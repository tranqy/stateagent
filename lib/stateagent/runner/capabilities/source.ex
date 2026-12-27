defmodule Stateagent.Runner.Capabilities.Source do
  @moduledoc """
  Describes where a runner capability snapshot came from.

  Provider discovery payloads are intentionally opaque. `raw` retains the
  exact provider value while the other fields give the harness stable metadata
  it can persist and present without understanding that payload.
  """

  @kinds [:discovered, :configured, :curated, :provider_default, :unknown]

  @enforce_keys [:kind]
  defstruct [:kind, :version, :observed_at, :raw, metadata: %{}]

  @type kind :: :discovered | :configured | :curated | :provider_default | :unknown
  @type t :: %__MODULE__{
          kind: kind(),
          version: String.t() | nil,
          observed_at: DateTime.t() | nil,
          raw: term(),
          metadata: map()
        }

  @doc "Builds validated source metadata without interpreting `raw`."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid_source, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    kind = Map.get(attrs, :kind)
    version = Map.get(attrs, :version)
    observed_at = Map.get(attrs, :observed_at)
    metadata = Map.get(attrs, :metadata, %{})

    cond do
      kind not in @kinds ->
        {:error, {:invalid_source, :kind, kind}}

      not is_nil(version) and not is_binary(version) ->
        {:error, {:invalid_source, :version, version}}

      not is_nil(observed_at) and not match?(%DateTime{}, observed_at) ->
        {:error, {:invalid_source, :observed_at, observed_at}}

      not is_map(metadata) ->
        {:error, {:invalid_source, :metadata, metadata}}

      true ->
        {:ok,
         %__MODULE__{
           kind: kind,
           version: version,
           observed_at: observed_at,
           raw: Map.get(attrs, :raw),
           metadata: metadata
         }}
    end
  end
end
