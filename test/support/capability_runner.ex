defmodule Stateagent.Test.CapabilityRunner do
  @moduledoc false

  @behaviour Stateagent.Runner

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source

  @impl true
  def capabilities(opts) do
    case Keyword.fetch(opts, :capabilities) do
      {:ok, capabilities} -> {:ok, capabilities}
      :error -> default_capabilities(opts)
    end
  end

  defp default_capabilities(opts) do
    model_value = Keyword.get(opts, :model_value, {:future, %{model: "exact/model"}})
    permission_value = Keyword.get(opts, :permission_value, ["--future-mode", "guarded"])

    {:ok, source} =
      Source.new(
        kind: :discovered,
        version: "future-1",
        observed_at: ~U[2026-08-27 12:00:00Z],
        raw: %{"models" => [%{"id" => "exact/model"}]}
      )

    {:ok, model} =
      Model.new(
        id: "future/exact-model",
        label: "Exact Model",
        provider_value: model_value
      )

    {:ok, permission_mode} =
      PermissionMode.new(
        id: "future/guarded",
        label: "Guarded",
        description: "Provider-managed prompts guard command execution.",
        provider_value: permission_value,
        filesystem: :provider_managed,
        commands: :prompt,
        network: :provider_managed,
        confirmation: :required
      )

    Capabilities.new(
      runner_id: "future",
      provider_id: "future-provider",
      availability: :available,
      source: source,
      models: [model],
      permission_modes: [permission_mode]
    )
  end

  @impl true
  def first_turn(_prompt, _opts), do: {:error, :not_implemented}

  @impl true
  def continue_turn(_state, _message, _opts), do: {:error, :not_implemented}

  @impl true
  def recoverable?(_reason), do: false
end
