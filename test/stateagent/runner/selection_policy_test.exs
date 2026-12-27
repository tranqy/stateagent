defmodule Stateagent.Runner.SelectionPolicyTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events.Event
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionDefaults
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Test.CapabilityRunner
  alias Stateagent.Workspaces.Workspace

  test "persists independent harness and runner defaults as public ids" do
    assert {:ok, harness} =
             SelectionDefaults.put_harness_default("future", %{
               model_id: "model/harness",
               permission_mode_id: "permission/harness"
             })

    assert {:ok, runner} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/runner",
               permission_mode_id: "permission/runner"
             })

    assert harness.scope == "harness"
    assert runner.scope == "runner"
    assert SelectionDefaults.get_harness_default("future").model_id == "model/harness"
    assert SelectionDefaults.get_runner_default("future").model_id == "model/runner"

    assert {:ok, updated} =
             SelectionDefaults.put_runner_default("future", %{model_id: "model/new-runner"})

    assert updated.model_id == "model/new-runner"
    assert updated.permission_mode_id == "permission/runner"

    assert {:error, changeset} =
             SelectionDefaults.put_harness_default("future", %{model_id: " "})

    assert "must be a non-empty public id" in errors_on(changeset).model_id
  end

  test "resolves session, runner, harness, and provider precedence independently per kind" do
    capabilities = capabilities()

    assert {:ok, _default} =
             SelectionDefaults.put_harness_default("future", %{
               model_id: "model/harness",
               permission_mode_id: "permission/harness"
             })

    assert {:ok, _default} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/runner",
               permission_mode_id: "permission/runner"
             })

    assert {:ok, requested} =
             RequestedSelections.new(
               model_id: "model/session",
               permission_mode_id: "permission/session"
             )

    assert {:ok, session_policy} = resolve(capabilities, requested)

    assert {session_policy.model.effective.id, session_policy.model.source} ==
             {"model/session", :session_override}

    assert {session_policy.permission_mode.effective.id, session_policy.permission_mode.source} ==
             {"permission/session", :session_override}

    assert {:ok, empty} = RequestedSelections.new(%{})
    assert {:ok, runner_policy} = resolve(capabilities, empty)

    assert {runner_policy.model.effective.id, runner_policy.model.source} ==
             {"model/runner", :runner_default}

    assert {runner_policy.permission_mode.effective.id, runner_policy.permission_mode.source} ==
             {"permission/runner", :runner_default}

    assert {:ok, _default} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: nil,
               permission_mode_id: nil
             })

    assert {:ok, harness_policy} = resolve(capabilities, empty)

    assert {harness_policy.model.effective.id, harness_policy.model.source} ==
             {"model/harness", :harness_default}

    assert {harness_policy.permission_mode.effective.id, harness_policy.permission_mode.source} ==
             {"permission/harness", :harness_default}

    assert {:ok, _default} =
             SelectionDefaults.put_harness_default("future", %{
               model_id: nil,
               permission_mode_id: nil
             })

    assert {:ok, provider_policy} = resolve(capabilities, empty)

    assert {provider_policy.model.effective.id, provider_policy.model.source} ==
             {"model/provider", :provider_default}

    assert {provider_policy.permission_mode.effective.id, provider_policy.permission_mode.source} ==
             {"permission/provider", :provider_default}
  end

  test "the first configured default is authoritative and never falls through when invalid" do
    capabilities = capabilities()

    assert {:ok, _default} =
             SelectionDefaults.put_harness_default("future", %{model_id: "model/harness"})

    assert {:ok, _default} =
             SelectionDefaults.put_runner_default("future", %{model_id: "model/removed"})

    assert {:ok, empty} = RequestedSelections.new(%{})

    assert {:error,
            %SelectionError{
              code: :unsupported_selection,
              requested: "model/removed",
              available: available
            }} = resolve(capabilities, empty)

    assert "model/harness" in available
  end

  test "stale and unknown capabilities fail closed even when no selection was requested" do
    stale = Capabilities.mark_stale(capabilities(), :refresh_required)

    assert {:ok, _default} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/runner",
               permission_mode_id: "permission/runner"
             })

    assert {:ok, requested} =
             RequestedSelections.new(
               model_id: "model/session",
               permission_mode_id: "permission/session"
             )

    assert {:error, %SelectionError{code: :capabilities_stale, requested: "model/session"}} =
             resolve(stale, requested)

    unknown = Capabilities.unknown("future", reason: :discovery_not_implemented)
    assert {:error, %SelectionError{code: :capabilities_unknown}} = resolve(unknown, requested)

    assert {:ok, empty} = RequestedSelections.new(%{})

    assert {:error, %SelectionError{code: :capabilities_unknown, requested: nil}} =
             resolve(Capabilities.unknown("other"), empty)

    unavailable = Capabilities.unavailable("other", reason: :runner_missing)

    assert {:error, %SelectionError{code: :capabilities_unavailable, requested: nil}} =
             resolve(unavailable, empty)
  end

  test "nil selections require an explicit available provider-owned compatibility declaration" do
    {:ok, source} = Source.new(kind: :configured, version: "provider-owned-v1")

    {:ok, compatible} =
      Capabilities.new(
        runner_id: "other",
        availability: :available,
        source: source,
        metadata: %{
          nil_selection_compatibility: %{
            model: :provider_owned,
            permission_mode: :provider_owned
          }
        }
      )

    assert {:ok, empty} = RequestedSelections.new(%{})
    assert {:ok, empty_policy} = resolve(compatible, empty)
    assert is_nil(empty_policy.model)
    assert is_nil(empty_policy.permission_mode)

    persisted = SelectionPolicy.to_event_payload(empty_policy)

    assert {:ok, stored} =
             SelectionPolicy.load_session([
               %Event{type: "session.started", payload: %{"selections" => persisted}}
             ])

    assert {:error, %SelectionError{code: :capabilities_unknown, requested: nil}} =
             SelectionPolicy.restore(CapabilityRunner, stored,
               capabilities: Capabilities.unknown("other")
             )

    assert {:ok, undeclared} =
             Capabilities.new(
               runner_id: "other",
               availability: :available,
               source: source
             )

    assert {:error, %SelectionError{code: :selection_required, kind: :model}} =
             resolve(undeclared, empty)
  end

  test "event persistence omits provider values and restoration freezes effective ids and sources" do
    capabilities = capabilities()

    assert {:ok, _default} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/runner",
               permission_mode_id: "permission/runner"
             })

    assert {:ok, requested} = RequestedSelections.new(%{})
    assert {:ok, original} = resolve(capabilities, requested)
    persisted = SelectionPolicy.to_event_payload(original)

    refute inspect(persisted) =~ "opaque-provider-value"
    assert persisted["schema_version"] == 2

    assert %{"algorithm" => "sha256", "revision" => 1, "value" => fingerprint} =
             persisted["semantic_fingerprint"]

    assert byte_size(fingerprint) == 64

    events = [
      %Event{type: "session.started", payload: %{"selections" => persisted}}
    ]

    assert {:ok, stored} = SelectionPolicy.load_session(events)
    assert stored.schema_version == 2
    assert stored.model == %{id: "model/runner", source: :runner_default}
    assert stored.permission_mode == %{id: "permission/runner", source: :runner_default}

    assert {:ok, _changed} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/session",
               permission_mode_id: "permission/session"
             })

    assert {:ok, restored} =
             SelectionPolicy.restore(CapabilityRunner, stored, capabilities: capabilities)

    assert {restored.model.effective.id, restored.model.source} ==
             {"model/runner", :runner_default}

    assert {restored.permission_mode.effective.id, restored.permission_mode.source} ==
             {"permission/runner", :runner_default}
  end

  test "schema-v2 persistence requires an exact, valid semantic fingerprint" do
    capabilities = capabilities()
    assert {:ok, requested} = RequestedSelections.new(%{})
    assert {:ok, policy} = resolve(capabilities, requested)
    persisted = SelectionPolicy.to_event_payload(policy)
    valid_fingerprint = persisted["semantic_fingerprint"]

    invalid_fingerprints = [
      {Map.delete(persisted, "semantic_fingerprint"), :missing},
      {Map.put(persisted, "semantic_fingerprint", nil), :null},
      {Map.put(persisted, "semantic_fingerprint", "not-a-map"), :invalid_type},
      {
        put_in(persisted, ["semantic_fingerprint", "value"], 123),
        :invalid_value_type
      },
      {
        put_in(persisted, ["semantic_fingerprint", "value"], "too-short"),
        :invalid_value_length
      },
      {
        put_in(
          persisted,
          ["semantic_fingerprint", "value"],
          String.duplicate("g", 64)
        ),
        :invalid_value_format
      },
      {
        Map.put(
          persisted,
          "semantic_fingerprint",
          Map.put(valid_fingerprint, "unexpected", "do-not-echo")
        ),
        :invalid_value_format
      }
    ]

    for {invalid_payload, reason} <- invalid_fingerprints do
      event = %Event{type: "session.started", payload: %{"selections" => invalid_payload}}

      assert {:error,
              {:invalid_persisted_selections,
               %{schema_version: 2, field: :semantic_fingerprint, reason: ^reason}}} =
               SelectionPolicy.load_session([event])
    end

    malformed =
      Map.put(persisted, "semantic_fingerprint", %{
        "algorithm" => "sha512",
        "revision" => 1,
        "value" => String.duplicate("a", 64),
        "raw" => "do-not-echo"
      })

    assert {:error, error} =
             SelectionPolicy.load_session([
               %Event{type: "session.started", payload: %{"selections" => malformed}}
             ])

    refute inspect(error) =~ "do-not-echo"
  end

  test "restoration rejects selections that disappeared or became stale" do
    capabilities = capabilities()
    assert {:ok, requested} = RequestedSelections.new(model_id: "model/session")
    assert {:ok, original} = resolve(capabilities, requested)

    {:ok, stored} =
      SelectionPolicy.load_session([
        %Event{
          type: "session.started",
          payload: %{"selections" => SelectionPolicy.to_event_payload(original)}
        }
      ])

    without_session =
      capabilities(models: Enum.reject(capabilities.models, &(&1.id == "model/session")))

    assert {:error, %SelectionError{code: :unsupported_selection, requested: "model/session"}} =
             SelectionPolicy.restore(CapabilityRunner, stored, capabilities: without_session)

    assert {:error, %SelectionError{code: :capabilities_stale}} =
             SelectionPolicy.restore(CapabilityRunner, stored,
               capabilities: Capabilities.mark_stale(capabilities, :expired)
             )
  end

  test "semantic fingerprints reject unchanged ids with changed opaque mappings or consequences" do
    capabilities = capabilities()
    assert {:ok, requested} = RequestedSelections.new(%{})
    assert {:ok, original} = resolve(capabilities, requested)
    expected = SelectionPolicy.to_event_payload(original)

    remapped_models =
      Enum.map(capabilities.models, fn
        %{id: "model/provider"} = model ->
          %{model | provider_value: {:remapped, :without_public_leak}}

        model ->
          model
      end)

    remapped = capabilities(models: remapped_models)
    assert {:ok, remapped_policy} = resolve(remapped, requested)

    assert {:error, {:selection_preview_changed, _expected, actual}} =
             SelectionPolicy.verify_expected(remapped_policy, expected)

    refute inspect(actual) =~ "remapped"
    refute inspect(actual) =~ "opaque_provider_value"

    broadened_permissions =
      Enum.map(capabilities.permission_modes, fn
        %{id: "permission/provider"} = permission ->
          %{permission | commands: :allowed, confirmation: :none}

        permission ->
          permission
      end)

    broadened = capabilities(permission_modes: broadened_permissions)

    assert {:ok, broadened_policy} = resolve(broadened, requested)
    refute broadened_policy.semantic_fingerprint == original.semantic_fingerprint
  end

  test "v2 restoration cannot bypass semantic drift while v1 keeps explicit compatibility" do
    capabilities = capabilities()
    assert {:ok, requested} = RequestedSelections.new(%{})
    assert {:ok, original} = resolve(capabilities, requested)

    {:ok, stored} =
      SelectionPolicy.load_session([
        %Event{
          type: "session.started",
          payload: %{"selections" => SelectionPolicy.to_event_payload(original)}
        }
      ])

    changed_models =
      Enum.map(capabilities.models, fn
        %{id: "model/provider"} = model -> %{model | provider_value: :changed_mapping}
        model -> model
      end)

    changed = capabilities(models: changed_models)

    assert {:error, {:selection_semantics_changed, expected, actual}} =
             SelectionPolicy.restore(CapabilityRunner, stored, capabilities: changed)

    assert expected == original.semantic_fingerprint
    refute actual == expected
    refute inspect({expected, actual}) =~ "changed_mapping"

    persisted = SelectionPolicy.to_event_payload(original)

    for bypass_payload <- [
          Map.put(persisted, "semantic_fingerprint", nil),
          Map.delete(persisted, "semantic_fingerprint")
        ] do
      assert {:error,
              {:invalid_persisted_selections, %{schema_version: 2, field: :semantic_fingerprint}}} =
               SelectionPolicy.load_session([
                 %Event{type: "session.started", payload: %{"selections" => bypass_payload}}
               ])
    end

    legacy_payload =
      persisted
      |> Map.put("schema_version", 1)
      |> Map.delete("semantic_fingerprint")

    assert {:ok, legacy} =
             SelectionPolicy.load_session([
               %Event{type: "session.started", payload: %{"selections" => legacy_payload}}
             ])

    assert legacy.semantic_fingerprint == nil
    assert legacy.schema_version == 1

    assert {:ok, _restored} =
             SelectionPolicy.restore(CapabilityRunner, legacy, capabilities: changed)

    assert {:error,
            {:invalid_persisted_selections,
             %{schema_version: 2, field: :semantic_fingerprint, reason: :null}}} =
             SelectionPolicy.restore(
               CapabilityRunner,
               %{stored | semantic_fingerprint: nil},
               capabilities: changed
             )
  end

  test "broad permission acknowledgement is bound to runner, selection fingerprint, and workspace" do
    capabilities = capabilities()
    assert {:ok, requested} = RequestedSelections.new(%{})
    assert {:ok, policy} = resolve(capabilities, requested)

    workspace = %Workspace{
      session_id: "sess-ack",
      kind: :project,
      path: "/tmp/project-a",
      project_id: 1
    }

    acknowledgement = SelectionPolicy.permission_acknowledgement(policy, workspace)
    assert SelectionPolicy.confirmation_required?(policy)

    assert {:error, {:permission_acknowledgement_required, ^acknowledgement}} =
             SelectionPolicy.verify_permission_acknowledgement(policy, workspace, nil)

    assert :ok =
             SelectionPolicy.verify_permission_acknowledgement(
               policy,
               workspace,
               acknowledgement
             )

    changed_workspace = %{workspace | path: "/tmp/project-b", project_id: 2}

    assert {:error, {:permission_acknowledgement_invalid, _context}} =
             SelectionPolicy.verify_permission_acknowledgement(
               policy,
               changed_workspace,
               acknowledgement
             )
  end

  defp resolve(capabilities, requested) do
    SelectionPolicy.resolve(CapabilityRunner, requested, capabilities: capabilities)
  end

  defp capabilities(overrides \\ []) do
    {:ok, source} = Source.new(kind: :curated, version: "selection-policy-v1")

    models =
      Keyword.get_lazy(overrides, :models, fn ->
        for name <- ~w(session runner harness provider) do
          {:ok, model} =
            Model.new(
              id: "model/#{name}",
              label: String.capitalize(name),
              provider_value: {:opaque_provider_value, name}
            )

          model
        end
      end)

    permission_modes =
      Keyword.get_lazy(overrides, :permission_modes, fn ->
        for name <- ~w(session runner harness provider) do
          {:ok, mode} =
            PermissionMode.new(
              id: "permission/#{name}",
              label: String.capitalize(name),
              description: "#{name} permission policy",
              provider_value: {:opaque_provider_value, name},
              filesystem: :provider_managed,
              commands: :prompt,
              network: :provider_managed,
              confirmation: :required
            )

          mode
        end
      end)

    {:ok, capabilities} =
      Capabilities.new(
        runner_id: "future",
        provider_id: "future-provider",
        availability: :available,
        source: source,
        models: models,
        permission_modes: permission_modes,
        metadata: %{
          provider_defaults: %{
            model_id: "model/provider",
            permission_mode_id: "permission/provider"
          }
        }
      )

    capabilities
  end
end
