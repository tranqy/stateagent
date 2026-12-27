defmodule Stateagent.Delegation.HarnessIdentity do
  @moduledoc """
  Stable, provider-neutral identity for a delegable harness.

  This record intentionally excludes discovered capabilities and raw provider
  values. A harness keeps this identity as its installed/discovered features
  change; adapters retain provider-specific identifiers at their boundary.
  """

  @enforce_keys [:id, :kind, :label]
  defstruct [:id, :kind, :label, metadata: %{}]

  @type kind :: :native | :external | :custom
  @type t :: %__MODULE__{id: String.t(), kind: kind(), label: String.t(), metadata: map()}

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {atom(), atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    with :ok <- string(:id, attrs[:id]),
         :ok <- member(:kind, attrs[:kind], [:native, :external, :custom]),
         :ok <- string(:label, attrs[:label]),
         :ok <- map(:metadata, Map.get(attrs, :metadata, %{})) do
      {:ok, struct!(__MODULE__, attrs)}
    end
  end

  defp string(field, value) when is_binary(value) do
    if String.trim(value) == "", do: {:error, {:invalid_identity, field, value}}, else: :ok
  end

  defp string(field, value), do: {:error, {:invalid_identity, field, value}}

  defp member(field, value, allowed) do
    if value in allowed, do: :ok, else: {:error, {:invalid_identity, field, value}}
  end

  defp map(_field, value) when is_map(value), do: :ok
  defp map(field, value), do: {:error, {:invalid_identity, field, value}}
end
