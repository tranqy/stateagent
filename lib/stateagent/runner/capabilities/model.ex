defmodule Stateagent.Runner.Capabilities.Model do
  @moduledoc """
  A model choice exposed by one runner.

  `id` is a durable, runner-scoped selection identifier. `provider_value` is
  opaque and is passed back to that runner's adapter unchanged; callers must
  never infer cross-provider compatibility from `id` or `label`.
  """

  @availabilities [:available, :stale, :unknown, :unavailable]

  @enforce_keys [:id, :label, :provider_value]
  defstruct [:id, :label, :provider_value, availability: :available, metadata: %{}]

  @type availability :: :available | :stale | :unknown | :unavailable
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          provider_value: term(),
          availability: availability(),
          metadata: map()
        }

  @doc "Builds a validated model capability while preserving `provider_value` exactly."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid_model, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    id = Map.get(attrs, :id)
    label = Map.get(attrs, :label)
    availability = Map.get(attrs, :availability, :available)
    metadata = Map.get(attrs, :metadata, %{})

    cond do
      not present_string?(id) ->
        {:error, {:invalid_model, :id, id}}

      not present_string?(label) ->
        {:error, {:invalid_model, :label, label}}

      not Map.has_key?(attrs, :provider_value) ->
        {:error, {:invalid_model, :provider_value, :missing}}

      availability not in @availabilities ->
        {:error, {:invalid_model, :availability, availability}}

      not is_map(metadata) ->
        {:error, {:invalid_model, :metadata, metadata}}

      true ->
        {:ok,
         %__MODULE__{
           id: id,
           label: label,
           provider_value: Map.fetch!(attrs, :provider_value),
           availability: availability,
           metadata: metadata
         }}
    end
  end

  defp present_string?(value), do: is_binary(value) and String.trim(value) != ""
end
