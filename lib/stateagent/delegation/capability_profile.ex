defmodule Stateagent.Delegation.CapabilityProfile do
  @moduledoc """
  Normalized, volatile capability snapshot for delegation candidates.

  `identity` is stable; this profile is a separately refreshed observation.
  `:unknown`, `:stale`, and `:unavailable` are explicit non-launchable states.
  All sets use public, provider-neutral terms. Exact model and provider values
  remain in `Stateagent.Runner.Capabilities` and are never copied here.

  `from_runner_capabilities/2` consumes an existing discovery result;
  it does not run discovery or reinterpret adapter-private model values.
  """

  alias Stateagent.Delegation.HarnessIdentity
  alias Stateagent.Runner.Capabilities

  @states [:available, :stale, :unknown, :unavailable]
  @set_fields [:tools, :task_categories, :model_features]
  @enforce_keys [:identity, :availability]
  defstruct [
    :identity,
    :availability,
    :observed_at,
    :reason,
    tools: MapSet.new(),
    task_categories: MapSet.new(),
    model_features: MapSet.new(),
    context: %{},
    workspace: %{},
    permissions: %{},
    continuation: %{},
    concurrency: %{},
    hints: %{},
    metadata: %{}
  ]

  @type availability :: :available | :stale | :unknown | :unavailable
  @type t :: %__MODULE__{
          identity: HarnessIdentity.t(),
          availability: availability(),
          observed_at: DateTime.t() | nil,
          reason: term(),
          tools: MapSet.t(),
          task_categories: MapSet.t(),
          model_features: MapSet.t(),
          context: map(),
          workspace: map(),
          permissions: map(),
          continuation: map(),
          concurrency: map(),
          hints: map(),
          metadata: map()
        }

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {atom(), atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    with :ok <- identity(attrs[:identity]),
         :ok <- state(attrs[:availability]),
         :ok <- datetime(attrs[:observed_at]),
         :ok <- maps(attrs),
         {:ok, sets} <- sets(attrs) do
      {:ok, struct!(__MODULE__, Map.merge(attrs, sets))}
    end
  end

  @doc "Projects existing runner discovery data into a delegation profile without a new probe."
  @spec from_runner_capabilities(HarnessIdentity.t(), Capabilities.t(), map()) ::
          {:ok, t()} | {:error, term()}
  def from_runner_capabilities(
        %HarnessIdentity{} = identity,
        %Capabilities{} = snapshot,
        attrs \\ %{}
      ) do
    source = snapshot.source

    attrs =
      Map.merge(attrs, %{
        identity: identity,
        availability: snapshot.availability,
        observed_at: source.observed_at,
        reason: snapshot.reason,
        permissions: public_permissions(snapshot),
        metadata: Map.put(Map.get(attrs, :metadata, %{}), :runner_id, snapshot.runner_id)
      })

    new(attrs)
  end

  defp public_permissions(snapshot) do
    modes =
      snapshot.permission_modes
      |> Enum.filter(&(&1.availability == :available))
      |> Enum.map(fn mode ->
        %{
          "id" => mode.id,
          "label" => mode.label,
          "description" => mode.description,
          "filesystem" => Atom.to_string(mode.filesystem),
          "commands" => Atom.to_string(mode.commands),
          "network" => Atom.to_string(mode.network),
          "confirmation" => Atom.to_string(mode.confirmation)
        }
      end)

    %{"modes" => modes}
  end

  defp identity(%HarnessIdentity{}), do: :ok
  defp identity(value), do: {:error, {:invalid_profile, :identity, value}}
  defp state(value) when value in @states, do: :ok
  defp state(value), do: {:error, {:invalid_profile, :availability, value}}
  defp datetime(nil), do: :ok
  defp datetime(%DateTime{}), do: :ok
  defp datetime(value), do: {:error, {:invalid_profile, :observed_at, value}}

  defp maps(attrs) do
    case Enum.find(
           [:context, :workspace, :permissions, :continuation, :concurrency, :hints, :metadata],
           fn key -> not is_map(Map.get(attrs, key, %{})) end
         ) do
      nil -> :ok
      key -> {:error, {:invalid_profile, key, Map.get(attrs, key)}}
    end
  end

  defp sets(attrs) do
    Enum.reduce_while(@set_fields, {:ok, %{}}, fn key, {:ok, acc} ->
      case Map.get(attrs, key, MapSet.new()) do
        %MapSet{} = value -> {:cont, {:ok, Map.put(acc, key, value)}}
        value when is_list(value) -> {:cont, {:ok, Map.put(acc, key, MapSet.new(value))}}
        value -> {:halt, {:error, {:invalid_profile, key, value}}}
      end
    end)
  end
end
