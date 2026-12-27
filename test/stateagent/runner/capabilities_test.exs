defmodule Stateagent.Runner.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias Stateagent.Runner
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.Selection
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Test.CapabilityRunner

  test "every supported runner exposes the shared capability callback" do
    assert Enum.map(Catalog.entries(), & &1.id) == ~w(native claude codex opencode)

    for %{id: id, module: module} <- Catalog.entries() do
      assert Code.ensure_loaded?(module)
      assert function_exported?(module, :capabilities, 1)
      assert {:ok, ^module} = Catalog.fetch(id)
    end
  end

  test "runner behaviour includes capability discovery without changing turn callbacks" do
    callbacks = Runner.behaviour_info(:callbacks)

    assert {:capabilities, 1} in callbacks
    assert {:first_turn, 2} in callbacks
    assert {:continue_turn, 3} in callbacks
    assert {:recoverable?, 1} in callbacks
  end

  test "an extension runner preserves provider payloads behind neutral metadata" do
    raw_model = {:provider_tuple, %{"modelID" => "m/1", "flags" => ["exact"]}}
    raw_permission = %{"sandbox" => "guarded", "approval" => ["command"]}

    assert {:ok, %Capabilities{} = capabilities} =
             CapabilityRunner.capabilities(
               model_value: raw_model,
               permission_value: raw_permission
             )

    assert capabilities.runner_id == "future"
    assert capabilities.provider_id == "future-provider"
    assert capabilities.availability == :available
    assert capabilities.source.kind == :discovered
    assert capabilities.source.version == "future-1"
    assert capabilities.source.raw == %{"models" => [%{"id" => "exact/model"}]}

    assert [model] = capabilities.models
    assert model.id == "future/exact-model"
    assert model.label == "Exact Model"
    assert model.provider_value === raw_model

    assert [permission] = capabilities.permission_modes
    assert permission.id == "future/guarded"
    assert permission.provider_value === raw_permission
    assert permission.filesystem == :provider_managed
    assert permission.commands == :prompt
    assert permission.network == :provider_managed
    assert permission.confirmation == :required
  end

  test "selection returns the exact provider value for explicit requests" do
    capabilities = available_capabilities()
    requested = Selection.choice("model/one", :session_override)

    assert {:ok, selection} =
             Selection.resolve(capabilities, :model, requested, [
               Selection.choice("model/two", :runner_default)
             ])

    assert selection.requested == requested
    assert selection.effective.id == "model/one"
    assert selection.source == :session_override
    assert selection.fallback == nil
    assert Selection.provider_value(selection) === %{"providerID" => "p", "modelID" => "one"}
  end

  test "fallbacks are used only when the explicit request is absent" do
    capabilities = available_capabilities()
    fallback = Selection.choice("model/two", :runner_default)

    assert {:ok, selection} = Selection.resolve(capabilities, :model, nil, [nil, fallback])
    assert selection.requested == nil
    assert selection.effective.id == "model/two"
    assert selection.source == :runner_default
    assert selection.fallback == fallback

    assert {:error,
            %SelectionError{
              code: :unsupported_selection,
              requested: "removed/model",
              available: ["model/one", "model/two"]
            }} =
             Selection.resolve(
               capabilities,
               :model,
               Selection.choice("removed/model", :session_override),
               [fallback]
             )
  end

  test "stale snapshots retain display values but reject execution" do
    capabilities = Capabilities.mark_stale(available_capabilities(), :refresh_failed)

    assert Enum.map(capabilities.models, & &1.id) == ["model/one", "model/two"]

    assert {:error,
            %SelectionError{
              code: :capabilities_stale,
              availability: :stale,
              requested: "model/one",
              details: %{reason: :refresh_failed}
            }} = Capabilities.validate_selection(capabilities, :model, "model/one")
  end

  test "per-value unknown, unavailable, and stale states are distinct" do
    for {availability, code} <- [
          unknown: :selection_unknown,
          unavailable: :selection_unavailable,
          stale: :selection_stale
        ] do
      {:ok, model} =
        Model.new(
          id: Atom.to_string(availability),
          label: "Unavailable model",
          provider_value: availability,
          availability: availability
        )

      capabilities = available_capabilities(models: [model])

      assert {:error,
              %SelectionError{
                code: ^code,
                availability: ^availability,
                available: []
              }} =
               Capabilities.validate_selection(
                 capabilities,
                 :model,
                 Atom.to_string(availability)
               )
    end
  end

  test "permission ids validate runner-local semantics without exposing invocation flags" do
    capabilities = available_capabilities()

    assert {:ok, selection} =
             Selection.resolve(
               capabilities,
               :permission_mode,
               Selection.choice("permission/review", :harness_default)
             )

    assert selection.effective.label == "Review each command"
    assert selection.effective.description =~ "provider"
    assert selection.effective.commands == :prompt
    assert selection.effective.confirmation == :required
    assert Selection.provider_value(selection) === ["--approval-policy", "review"]
  end

  test "contracts reject malformed and duplicate public identifiers" do
    {:ok, source} = Source.new(kind: :configured)
    {:ok, duplicate} = Model.new(id: "same", label: "Same", provider_value: "raw")

    assert {:error, {:invalid_capabilities, :models, :duplicate_ids}} =
             Capabilities.new(
               runner_id: "future",
               availability: :available,
               source: source,
               models: [duplicate, duplicate]
             )

    assert {:error, {:invalid_model, :provider_value, :missing}} =
             Model.new(id: "model", label: "Model")

    assert {:error, {:invalid_permission_mode, :commands, :always}} =
             PermissionMode.new(
               id: "mode",
               label: "Mode",
               description: "Description",
               provider_value: "raw",
               commands: :always
             )
  end

  test "catalog rejects unknown runners instead of creating atoms" do
    assert {:error, :unknown_runner} = Catalog.capabilities("not-installed")
    assert :error = Catalog.fetch("not-installed")
  end

  defp available_capabilities(overrides \\ []) do
    {:ok, source} =
      Source.new(
        kind: :curated,
        version: "fixture-v1",
        raw: %{"preserved" => true}
      )

    models =
      Keyword.get_lazy(overrides, :models, fn ->
        [
          model("model/one", "One", %{"providerID" => "p", "modelID" => "one"}),
          model("model/two", "Two", {"p", "two"})
        ]
      end)

    {:ok, permission} =
      PermissionMode.new(
        id: "permission/review",
        label: "Review each command",
        description: "The provider prompts before command execution.",
        provider_value: ["--approval-policy", "review"],
        filesystem: :workspace_write,
        commands: :prompt,
        network: :provider_managed,
        confirmation: :required
      )

    {:ok, capabilities} =
      Capabilities.new(
        runner_id: "fixture",
        provider_id: "fixture-provider",
        availability: :available,
        source: source,
        models: models,
        permission_modes: [permission]
      )

    capabilities
  end

  defp model(id, label, provider_value) do
    {:ok, model} = Model.new(id: id, label: label, provider_value: provider_value)
    model
  end
end
