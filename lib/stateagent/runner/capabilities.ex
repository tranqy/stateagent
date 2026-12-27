defmodule Stateagent.Runner.Capabilities do
  @moduledoc """
  Provider-neutral capability snapshot exposed by a runner.

  The snapshot distinguishes four states:

    * `:available` — the values may be selected now
    * `:stale` — previously known values are retained for display, but cannot
      be launched without an explicit refresh/recovery path
    * `:unknown` — no trustworthy value set is known
    * `:unavailable` — the runner or provider is known to be unavailable

  Model and permission ids are scoped to `runner_id`. Exact provider values
  remain opaque inside each capability and are returned unchanged only after a
  successful validation.
  """

  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.SelectionError

  @availabilities [:available, :stale, :unknown, :unavailable]
  @kinds [:model, :permission_mode]

  @enforce_keys [:runner_id, :availability, :source]
  defstruct [
    :runner_id,
    :provider_id,
    :availability,
    :source,
    :reason,
    models: [],
    permission_modes: [],
    metadata: %{}
  ]

  @type availability :: :available | :stale | :unknown | :unavailable
  @type kind :: :model | :permission_mode
  @type t :: %__MODULE__{
          runner_id: String.t(),
          provider_id: String.t() | nil,
          availability: availability(),
          source: Source.t(),
          reason: term(),
          models: [Model.t()],
          permission_modes: [PermissionMode.t()],
          metadata: map()
        }

  @doc "Builds and validates a complete capability snapshot."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid_capabilities, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    runner_id = Map.get(attrs, :runner_id)
    provider_id = Map.get(attrs, :provider_id)
    availability = Map.get(attrs, :availability)
    source = Map.get(attrs, :source)
    models = Map.get(attrs, :models, [])
    permission_modes = Map.get(attrs, :permission_modes, [])
    metadata = Map.get(attrs, :metadata, %{})

    with :ok <- validate_string(:runner_id, runner_id),
         :ok <- validate_optional_string(:provider_id, provider_id),
         :ok <- validate_availability(availability),
         :ok <- validate_source(source),
         :ok <- validate_items(:models, models, Model),
         :ok <- validate_items(:permission_modes, permission_modes, PermissionMode),
         :ok <- validate_unique(:models, models),
         :ok <- validate_unique(:permission_modes, permission_modes),
         :ok <- validate_metadata(metadata) do
      {:ok,
       %__MODULE__{
         runner_id: runner_id,
         provider_id: provider_id,
         availability: availability,
         source: source,
         reason: Map.get(attrs, :reason),
         models: models,
         permission_modes: permission_modes,
         metadata: metadata
       }}
    end
  end

  @doc "Creates an explicit unknown snapshot; it is never treated as an empty available catalog."
  @spec unknown(String.t(), keyword()) :: t()
  def unknown(runner_id, opts \\ []) do
    source =
      Keyword.get_lazy(opts, :source, fn ->
        {:ok, source} = Source.new(kind: :unknown)
        source
      end)

    {:ok, capabilities} =
      new(
        runner_id: runner_id,
        provider_id: Keyword.get(opts, :provider_id),
        availability: :unknown,
        source: source,
        reason: Keyword.get(opts, :reason),
        metadata: Keyword.get(opts, :metadata, %{})
      )

    capabilities
  end

  @doc "Creates an explicit unavailable snapshot for a known absent runner/provider."
  @spec unavailable(String.t(), keyword()) :: t()
  def unavailable(runner_id, opts \\ []) do
    source =
      Keyword.get_lazy(opts, :source, fn ->
        {:ok, source} = Source.new(kind: :unknown)
        source
      end)

    {:ok, capabilities} =
      new(
        runner_id: runner_id,
        provider_id: Keyword.get(opts, :provider_id),
        availability: :unavailable,
        source: source,
        reason: Keyword.get(opts, :reason),
        metadata: Keyword.get(opts, :metadata, %{})
      )

    capabilities
  end

  @doc "Retains a snapshot's exact values but prevents them from being launched as current."
  @spec mark_stale(t(), term()) :: t()
  def mark_stale(%__MODULE__{} = capabilities, reason) do
    %{capabilities | availability: :stale, reason: reason}
  end

  @doc "Returns the capabilities of `kind` without making them cross-provider comparable."
  @spec list(t(), kind()) :: [Model.t()] | [PermissionMode.t()]
  def list(%__MODULE__{models: models}, :model), do: models
  def list(%__MODULE__{permission_modes: modes}, :permission_mode), do: modes

  @doc "Validates a runner-scoped id and returns its exact capability value."
  @spec validate_selection(t(), kind(), String.t()) ::
          {:ok, Model.t() | PermissionMode.t()} | {:error, SelectionError.t()}
  def validate_selection(%__MODULE__{} = capabilities, kind, id)
      when kind in @kinds and is_binary(id) do
    with :ok <- validate_snapshot_availability(capabilities, kind, id),
         {:ok, item} <- fetch_item(capabilities, kind, id),
         :ok <- validate_item_availability(capabilities, kind, item) do
      {:ok, item}
    end
  end

  def validate_selection(%__MODULE__{} = capabilities, kind, id) do
    {:error,
     selection_error(:invalid_selection, capabilities, kind,
       requested: if(is_binary(id), do: id, else: nil),
       details: %{value: id}
     )}
  end

  defp validate_snapshot_availability(%{availability: :available}, _kind, _id), do: :ok

  defp validate_snapshot_availability(capabilities, kind, id) do
    code =
      case capabilities.availability do
        :unknown -> :capabilities_unknown
        :unavailable -> :capabilities_unavailable
        :stale -> :capabilities_stale
      end

    {:error,
     selection_error(code, capabilities, kind,
       requested: id,
       availability: capabilities.availability,
       details: %{reason: capabilities.reason}
     )}
  end

  defp fetch_item(capabilities, kind, id) do
    case Enum.find(list(capabilities, kind), &(&1.id == id)) do
      nil ->
        {:error,
         selection_error(:unsupported_selection, capabilities, kind,
           requested: id,
           available: available_ids(capabilities, kind)
         )}

      item ->
        {:ok, item}
    end
  end

  defp validate_item_availability(_capabilities, _kind, %{availability: :available}), do: :ok

  defp validate_item_availability(capabilities, kind, item) do
    code =
      case item.availability do
        :unknown -> :selection_unknown
        :unavailable -> :selection_unavailable
        :stale -> :selection_stale
      end

    {:error,
     selection_error(code, capabilities, kind,
       requested: item.id,
       availability: item.availability,
       available: available_ids(capabilities, kind)
     )}
  end

  defp available_ids(capabilities, kind) do
    capabilities
    |> list(kind)
    |> Enum.filter(&(&1.availability == :available))
    |> Enum.map(& &1.id)
  end

  defp selection_error(code, capabilities, kind, attrs) do
    SelectionError.build(
      code,
      Keyword.merge(
        [kind: kind, runner_id: capabilities.runner_id, available: [], details: %{}],
        attrs
      )
    )
  end

  defp validate_string(field, value) do
    if is_binary(value) and String.trim(value) != "",
      do: :ok,
      else: {:error, {:invalid_capabilities, field, value}}
  end

  defp validate_optional_string(_field, nil), do: :ok
  defp validate_optional_string(field, value), do: validate_string(field, value)

  defp validate_availability(value) do
    if value in @availabilities,
      do: :ok,
      else: {:error, {:invalid_capabilities, :availability, value}}
  end

  defp validate_source(%Source{}), do: :ok
  defp validate_source(value), do: {:error, {:invalid_capabilities, :source, value}}

  defp validate_items(field, values, module) when is_list(values) do
    if Enum.all?(values, &is_struct(&1, module)),
      do: :ok,
      else: {:error, {:invalid_capabilities, field, values}}
  end

  defp validate_items(field, values, _module),
    do: {:error, {:invalid_capabilities, field, values}}

  defp validate_unique(field, values) do
    ids = Enum.map(values, & &1.id)

    if length(ids) == MapSet.size(MapSet.new(ids)),
      do: :ok,
      else: {:error, {:invalid_capabilities, field, :duplicate_ids}}
  end

  defp validate_metadata(value) when is_map(value), do: :ok
  defp validate_metadata(value), do: {:error, {:invalid_capabilities, :metadata, value}}
end
