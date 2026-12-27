defmodule Stateagent.Runner.Capabilities.PermissionMode do
  @moduledoc """
  Provider-neutral metadata for one runner-specific permission mode.

  The consequence fields are deliberately descriptive rather than a promise
  that different runners enforce identical sandboxes. The exact CLI flag or
  HTTP value remains opaque in `provider_value` and is returned to only the
  owning adapter.
  """

  @availabilities [:available, :stale, :unknown, :unavailable]
  @filesystem_levels [
    :none,
    :read_only,
    :workspace_write,
    :unrestricted,
    :provider_managed,
    :unknown
  ]
  @command_levels [:denied, :prompt, :allowed, :provider_managed, :unknown]
  @network_levels [:denied, :prompt, :allowed, :provider_managed, :unknown]

  @enforce_keys [:id, :label, :description, :provider_value]
  defstruct [
    :id,
    :label,
    :description,
    :provider_value,
    availability: :available,
    filesystem: :unknown,
    commands: :unknown,
    network: :unknown,
    confirmation: :none,
    metadata: %{}
  ]

  @type availability :: :available | :stale | :unknown | :unavailable
  @type filesystem ::
          :none | :read_only | :workspace_write | :unrestricted | :provider_managed | :unknown
  @type commands :: :denied | :prompt | :allowed | :provider_managed | :unknown
  @type network :: :denied | :prompt | :allowed | :provider_managed | :unknown
  @type confirmation :: :none | :required

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          description: String.t(),
          provider_value: term(),
          availability: availability(),
          filesystem: filesystem(),
          commands: commands(),
          network: network(),
          confirmation: confirmation(),
          metadata: map()
        }

  @doc "Builds validated neutral metadata while retaining the exact provider value."
  @spec new(map() | keyword()) ::
          {:ok, t()} | {:error, {:invalid_permission_mode, atom(), term()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    values = %{
      id: Map.get(attrs, :id),
      label: Map.get(attrs, :label),
      description: Map.get(attrs, :description),
      availability: Map.get(attrs, :availability, :available),
      filesystem: Map.get(attrs, :filesystem, :unknown),
      commands: Map.get(attrs, :commands, :unknown),
      network: Map.get(attrs, :network, :unknown),
      confirmation: Map.get(attrs, :confirmation, :none),
      metadata: Map.get(attrs, :metadata, %{})
    }

    with :ok <- validate_string(:id, values.id),
         :ok <- validate_string(:label, values.label),
         :ok <- validate_string(:description, values.description),
         :ok <- require_provider_value(attrs),
         :ok <- validate_member(:availability, values.availability, @availabilities),
         :ok <- validate_member(:filesystem, values.filesystem, @filesystem_levels),
         :ok <- validate_member(:commands, values.commands, @command_levels),
         :ok <- validate_member(:network, values.network, @network_levels),
         :ok <- validate_member(:confirmation, values.confirmation, [:none, :required]),
         :ok <- validate_metadata(values.metadata) do
      {:ok,
       %__MODULE__{
         id: values.id,
         label: values.label,
         description: values.description,
         provider_value: Map.fetch!(attrs, :provider_value),
         availability: values.availability,
         filesystem: values.filesystem,
         commands: values.commands,
         network: values.network,
         confirmation: values.confirmation,
         metadata: values.metadata
       }}
    end
  end

  defp validate_string(field, value) do
    if is_binary(value) and String.trim(value) != "" do
      :ok
    else
      {:error, {:invalid_permission_mode, field, value}}
    end
  end

  defp require_provider_value(attrs) do
    if Map.has_key?(attrs, :provider_value),
      do: :ok,
      else: {:error, {:invalid_permission_mode, :provider_value, :missing}}
  end

  defp validate_member(field, value, allowed) do
    if value in allowed,
      do: :ok,
      else: {:error, {:invalid_permission_mode, field, value}}
  end

  defp validate_metadata(value) when is_map(value), do: :ok
  defp validate_metadata(value), do: {:error, {:invalid_permission_mode, :metadata, value}}
end
