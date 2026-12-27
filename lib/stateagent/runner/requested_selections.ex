defmodule Stateagent.Runner.RequestedSelections do
  @moduledoc """
  Provider-neutral per-session selection overrides.

  Values are runner-scoped public ids. Provider values never enter this
  struct and therefore cannot leak into event persistence.
  """

  defstruct model_id: nil, permission_mode_id: nil

  @type t :: %__MODULE__{
          model_id: String.t() | nil,
          permission_mode_id: String.t() | nil
        }

  @doc "Builds validated requested overrides from atom- or string-keyed data."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid_selection, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    model_id = value(attrs, :model_id)
    permission_mode_id = value(attrs, :permission_mode_id)

    with :ok <- validate_id(:model_id, model_id),
         :ok <- validate_id(:permission_mode_id, permission_mode_id) do
      {:ok, %__MODULE__{model_id: model_id, permission_mode_id: permission_mode_id}}
    end
  end

  @doc "Returns the stable JSON-ready persisted shape."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = requested) do
    %{
      "model_id" => requested.model_id,
      "permission_mode_id" => requested.permission_mode_id
    }
  end

  defp value(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  defp validate_id(_field, nil), do: :ok

  defp validate_id(field, value) when is_binary(value) do
    if String.trim(value) == "",
      do: {:error, {:invalid_selection, field, value}},
      else: :ok
  end

  defp validate_id(field, value), do: {:error, {:invalid_selection, field, value}}
end
