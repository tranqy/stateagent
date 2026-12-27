defmodule Stateagent.Delegation.Preference do
  @moduledoc """
  A provider-neutral delegation preference at one explicit scope.

  Preference IDs are public `HarnessIdentity.id` values. Model terms are
  likewise public capability IDs and are kept under the harness they apply to;
  adapter-private provider values must never enter this contract.

  The `:persona` scope carries soft signals only: `preferred`,
  `avoided`, `priorities`, and optionally `routing_mode`. `forced` and
  `disallowed` are rejected at persona scope so persona editing stays out of
  permission-relevant configuration.
  """

  @scopes [:global, :project, :persona, :session, :dispatch]
  @routing_modes [:automatic, :ask_first, :manual_only]
  @signals [:cost, :speed, :quality]
  defstruct scope: nil,
            scope_id: nil,
            routing_mode: nil,
            forced: %{},
            preferred: %{},
            avoided: %{},
            disallowed: %{},
            priorities: %{}

  @type t :: %__MODULE__{}

  @spec new(map() | keyword()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    preference = struct!(__MODULE__, normalize(attrs))

    with :ok <- scope(preference.scope),
         :ok <- scope_id(preference.scope, preference.scope_id),
         :ok <- routing_mode(preference.routing_mode),
         :ok <- choices(preference),
         :ok <- priorities(preference.priorities),
         :ok <- contradictions(preference),
         :ok <- persona_soft_signals(preference) do
      {:ok, preference}
    end
  end

  @doc "Serializes the public, durable representation."
  def to_map(%__MODULE__{} = preference) do
    preference
    |> Map.from_struct()
    |> Map.update!(:scope, &Atom.to_string/1)
    |> maybe_stringify(:routing_mode)
    |> stringify_keys()
  end

  defp normalize(attrs) do
    defaults = Map.from_struct(struct(__MODULE__, scope: nil))

    Enum.reduce(defaults, %{}, fn {key, default}, acc ->
      value = Map.get(attrs, key, Map.get(attrs, Atom.to_string(key), default))
      Map.put(acc, key, atomize_value(key, value))
    end)
  end

  defp atomize_value(:scope, value) when is_binary(value), do: known_atom(value, @scopes)

  defp atomize_value(:routing_mode, value) when is_binary(value),
    do: known_atom(value, @routing_modes)

  defp atomize_value(_key, value), do: value
  defp known_atom(value, values), do: Enum.find(values, value, &(Atom.to_string(&1) == value))

  defp scope(value) when value in @scopes, do: :ok
  defp scope(value), do: {:error, {:invalid_preference, :scope, value}}
  defp scope_id(:global, nil), do: :ok
  defp scope_id(:global, "global"), do: :ok
  defp scope_id(:global, value), do: {:error, {:invalid_preference, :scope_id, value}}

  defp scope_id(_scope, value) when is_binary(value) do
    if String.trim(value) == "", do: {:error, {:invalid_preference, :scope_id, value}}, else: :ok
  end

  defp scope_id(_scope, value), do: {:error, {:invalid_preference, :scope_id, value}}
  defp routing_mode(nil), do: :ok
  defp routing_mode(value) when value in @routing_modes, do: :ok
  defp routing_mode(value), do: {:error, {:invalid_preference, :routing_mode, value}}

  defp choices(preference) do
    Enum.reduce_while([:forced, :preferred, :avoided, :disallowed], :ok, fn field, :ok ->
      case choice_map(Map.fetch!(preference, field)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp choice_map(map) when is_map(map) do
    if Enum.all?(map, fn {harness, models} -> public_id?(harness) and model_list?(models) end),
      do: :ok,
      else: {:error, {:invalid_preference, :choices, map}}
  end

  defp choice_map(value), do: {:error, {:invalid_preference, :choices, value}}
  defp model_list?(models), do: is_list(models) and Enum.all?(models, &public_id?/1)
  defp public_id?(id), do: is_binary(id) and String.trim(id) != ""

  defp priorities(priorities) when is_map(priorities) do
    if Enum.all?(priorities, fn {key, value} ->
         signal?(key) and value in [:low, :normal, :high, "low", "normal", "high"]
       end), do: :ok, else: {:error, {:invalid_preference, :priorities, priorities}}
  end

  defp priorities(value), do: {:error, {:invalid_preference, :priorities, value}}
  defp signal?(key) when is_atom(key), do: key in @signals
  defp signal?(key) when is_binary(key), do: key in Enum.map(@signals, &Atom.to_string/1)
  defp signal?(_), do: false

  defp contradictions(preference) do
    prohibited = MapSet.new(Map.keys(preference.disallowed))
    forced = MapSet.new(Map.keys(preference.forced))

    if MapSet.disjoint?(prohibited, forced),
      do: :ok,
      else:
        {:error,
         {:contradictory_preference, :forced_disallowed,
          MapSet.to_list(MapSet.intersection(prohibited, forced))}}
  end

  defp persona_soft_signals(%__MODULE__{scope: :persona} = preference) do
    forbidden =
      Enum.filter([:forced, :disallowed], fn field ->
        preference |> Map.fetch!(field) |> map_empty?() |> Kernel.!()
      end)

    if forbidden == [], do: :ok, else: {:error, {:persona_soft_signals_only, forbidden}}
  end

  defp persona_soft_signals(%__MODULE__{}), do: :ok

  defp map_empty?(map) when is_map(map), do: map == %{}

  defp maybe_stringify(map, key),
    do: if(map[key], do: Map.update!(map, key, &Atom.to_string/1), else: map)

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify_keys(value)} end)

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value
end
