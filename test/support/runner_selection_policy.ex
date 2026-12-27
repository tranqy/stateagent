defmodule Stateagent.Test.RunnerSelectionPolicy do
  @moduledoc false

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionPolicy

  def build(runner_id, model_value, permission_value) do
    {:ok, runner} = Catalog.fetch(runner_id)
    {:ok, source} = Source.new(kind: :curated, version: "adapter-selection-test-v1")

    {:ok, model} =
      Model.new(
        id: "selected-model",
        label: "Selected model",
        provider_value: model_value
      )

    {:ok, permission_mode} =
      PermissionMode.new(
        id: "selected-permission",
        label: "Selected permission",
        description: "Adapter selection fixture",
        provider_value: permission_value,
        filesystem: :provider_managed,
        commands: :provider_managed,
        network: :provider_managed
      )

    {:ok, capabilities} =
      Capabilities.new(
        runner_id: runner_id,
        provider_id: "test-provider",
        availability: :available,
        source: source,
        models: [model],
        permission_modes: [permission_mode],
        metadata: %{
          provider_defaults: %{
            model_id: model.id,
            permission_mode_id: permission_mode.id
          }
        }
      )

    {:ok, requested} = RequestedSelections.new(%{})
    {:ok, policy} = SelectionPolicy.resolve(runner, requested, capabilities: capabilities)
    policy
  end
end
