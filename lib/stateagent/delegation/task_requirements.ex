defmodule Stateagent.Delegation.TaskRequirements do
  @moduledoc """
  Provider-neutral requirements for delegated work and deterministic matching.

  `hard` constraints reject a candidate. `soft` constraints never reject it;
  each satisfied soft constraint contributes one point. Constraint keys use the
  normalized profile fields: `:tools`, `:task_categories`, `:model_features`,
  `:context`, `:workspace`, `:permissions`, `:continuation`, and `:concurrency`.
  Unknown or stale candidates fail every hard constraint explicitly.
  """

  alias Stateagent.Delegation.CapabilityProfile

  @keys [
    :tools,
    :task_categories,
    :model_features,
    :context,
    :workspace,
    :permissions,
    :continuation,
    :concurrency
  ]
  @enforce_keys []
  defstruct hard: %{}, soft: %{}

  @type match :: %{
          compatible?: boolean(),
          score: non_neg_integer(),
          unmet_hard: [atom()],
          met_soft: [atom()]
        }
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {atom(), atom(), term()}}
  @type t :: %__MODULE__{hard: map(), soft: map()}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    hard = Map.get(attrs, :hard, %{})
    soft = Map.get(attrs, :soft, %{})

    with :ok <- constraints(:hard, hard),
         :ok <- constraints(:soft, soft),
         do: {:ok, %__MODULE__{hard: hard, soft: soft}}
  end

  @spec match(CapabilityProfile.t(), t()) :: match()
  def match(%CapabilityProfile{} = profile, %__MODULE__{} = requirements) do
    unavailable = profile.availability != :available

    hard =
      requirements.hard
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reject(&(not unavailable and satisfied?(profile, &1, requirements.hard[&1])))

    soft =
      if unavailable,
        do: [],
        else:
          requirements.soft
          |> Map.keys()
          |> Enum.sort()
          |> Enum.filter(&satisfied?(profile, &1, requirements.soft[&1]))

    %{compatible?: hard == [], score: length(soft), unmet_hard: hard, met_soft: soft}
  end

  defp constraints(kind, values) when is_map(values) do
    case Enum.find(values, fn {key, value} -> key not in @keys or invalid?(value) end) do
      nil -> :ok
      {key, value} -> {:error, {:invalid_requirements, kind, {key, value}}}
    end
  end

  defp constraints(kind, value), do: {:error, {:invalid_requirements, kind, value}}

  defp invalid?(value),
    do:
      not (is_map(value) or is_list(value) or is_atom(value) or is_binary(value) or
             is_integer(value) or is_boolean(value))

  defp satisfied?(profile, key, required) when key in [:tools, :task_categories, :model_features],
    do: MapSet.subset?(MapSet.new(List.wrap(required)), Map.fetch!(profile, key))

  defp satisfied?(profile, key, required) when is_map(required),
    do:
      Enum.all?(required, fn {field, value} ->
        Map.get(Map.fetch!(profile, key), field) == value
      end)

  defp satisfied?(profile, key, required),
    do: Map.get(Map.fetch!(profile, key), :supported) == required
end
