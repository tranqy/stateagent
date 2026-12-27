defmodule Stateagent.Runner.CapabilityDiscoveryTest do
  use ExUnit.Case, async: true

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Claude, as: ClaudeRunner
  alias Stateagent.Runner.Claude.Discovery, as: ClaudeDiscovery
  alias Stateagent.Runner.Codex.Discovery, as: CodexDiscovery
  alias Stateagent.Runner.Native.Discovery, as: NativeDiscovery
  alias Stateagent.Runner.OpenCode.Discovery, as: OpenCodeDiscovery
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionFingerprint
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Test.CapabilityCodexProbe
  alias Stateagent.Test.CapabilityProcess

  @observed_at ~U[2026-08-27 14:00:00Z]

  test "native discovery preserves live OpenAI-compatible ids and raw response" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/inference/v1/models"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer secret"]

      Req.Test.json(conn, %{
        "object" => "list",
        "data" => [
          %{"id" => "accounts/acme/models/tool-model", "display_name" => "Tool Model"},
          %{"id" => "accounts/acme/models/other", "owned_by" => "acme"}
        ]
      })
    end)

    assert {:ok, capabilities} =
             NativeDiscovery.capabilities(
               observed_at: @observed_at,
               api_key: "secret",
               default_model: "accounts/acme/models/tool-model",
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert capabilities.availability == :available
    assert capabilities.source.kind == :discovered
    assert capabilities.source.version == "openai-models-v1"
    assert capabilities.source.observed_at == @observed_at
    assert capabilities.source.raw["object"] == "list"

    assert Enum.map(capabilities.models, & &1.id) == [
             "accounts/acme/models/tool-model",
             "accounts/acme/models/other"
           ]

    assert hd(capabilities.models).provider_value == "accounts/acme/models/tool-model"

    assert capabilities.metadata.provider_defaults == %{
             model_id: "accounts/acme/models/tool-model",
             permission_mode_id: "operator-approval"
           }

    assert [permission] = capabilities.permission_modes
    assert permission.id == "operator-approval"
    assert permission.provider_value == :operator_approval
  end

  # llama.cpp and vLLM do this. An operator's approval has to match the launch.
  test "native fingerprints agree when a server stamps each answer" do
    [first, second] =
      for stamp <- [1, 2] do
        Req.Test.stub(__MODULE__, fn conn ->
          Req.Test.json(conn, %{
            "data" => [
              %{
                "id" => "local/model",
                "created" => stamp,
                "permission" => [%{"id" => "modelperm-#{stamp}", "created" => stamp}]
              }
            ]
          })
        end)

        {:ok, capabilities} =
          NativeDiscovery.capabilities(
            observed_at: @observed_at,
            api_key: "secret",
            req_options: [plug: {Req.Test, __MODULE__}]
          )

        SelectionFingerprint.build(capabilities, nil, nil)
      end

    assert first == second
  end

  test "fingerprints agree when failed discoveries differ only in their error text" do
    [first, second] =
      for request_id <- ["req-1", "req-2"] do
        stub_status(404, %{"error" => "not found", "request_id" => request_id})

        {:ok, capabilities} =
          NativeDiscovery.capabilities(
            observed_at: @observed_at,
            api_key: "secret",
            default_model: "configured/model",
            req_options: [plug: {Req.Test, __MODULE__}]
          )

        assert capabilities.source.raw["request_id"] == request_id
        capabilities
      end

    fingerprint = &SelectionFingerprint.build(&1, nil, nil)
    assert fingerprint.(first) == fingerprint.(second)

    # Claude's fallback keeps its settings beside the error, and those do matter.
    [plan, bypass] =
      for mode <- ["plan", "bypass"] do
        raw = %{discovery: "error text", configuration: %{mode: mode}}
        %{first | source: %{first.source | raw: raw}}
      end

    refute fingerprint.(plan) == fingerprint.(bypass)
  end

  test "native uses only its configured model when live discovery fails" do
    stub_status(503, %{"error" => "offline"})

    assert {:ok, capabilities} =
             NativeDiscovery.capabilities(
               observed_at: @observed_at,
               default_model: "accounts/fireworks/models/kimi-k3",
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert capabilities.availability == :available
    assert capabilities.source.kind == :curated
    assert capabilities.source.version == "native-config-v1"
    assert capabilities.source.raw == %{"error" => "offline"}

    assert capabilities.reason ==
             {:using_curated_fallback, {:http_error, 503, %{"error" => "offline"}}}

    assert [%{id: "accounts/fireworks/models/kimi-k3"}] = capabilities.models
  end

  test "failed refresh retains the prior exact snapshot as stale" do
    previous = native_live_snapshot()
    stub_status(503, %{"error" => "offline"})

    assert {:ok, stale} =
             NativeDiscovery.capabilities(
               observed_at: ~U[2026-08-27 15:00:00Z],
               previous_capabilities: previous,
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert stale.availability == :stale
    assert stale.models === previous.models
    assert stale.source.raw === previous.source.raw
    assert stale.source.observed_at == @observed_at
    assert stale.source.metadata.refresh_attempted_at == ~U[2026-08-27 15:00:00Z]
    assert stale.source.metadata.refresh_error == {:http_error, 503, %{"error" => "offline"}}
    assert stale.reason == {:refresh_failed, {:http_error, 503, %{"error" => "offline"}}}
  end

  test "empty and malformed native results degrade to the deliberate fallback" do
    for body <- [%{"data" => []}, %{"models" => []}, %{"data" => [%{"name" => "no-id"}]}] do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, body) end)

      assert {:ok, capabilities} =
               NativeDiscovery.capabilities(
                 observed_at: @observed_at,
                 default_model: "configured/model",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert capabilities.source.kind == :curated
      assert [%{id: "configured/model"}] = capabilities.models
    end
  end

  test "Claude discovers installed permission choices and preserves exact CLI values" do
    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :claude_live],
               settings_files: [],
               claude_environment: %{}
             )

    assert capabilities.source.kind == :discovered
    assert capabilities.source.version == "2.1.246 (Claude Code)"
    assert is_binary(capabilities.source.raw.help)

    assert Enum.take(Enum.map(capabilities.models, & &1.id), 3) == ~w(fable opus sonnet)

    model_ids = Enum.map(capabilities.models, & &1.id)

    for id <- [
          "claude-fable-5",
          "claude-opus-5",
          "claude-sonnet-5",
          "claude-opus-4-8",
          "claude-opus-4-7",
          "claude-opus-4-6",
          "claude-sonnet-4-6",
          "claude-haiku-4-5-20251001"
        ] do
      assert id in model_ids
    end

    alias_model = Enum.find(capabilities.models, &(&1.id == "sonnet"))
    pinned_model = Enum.find(capabilities.models, &(&1.id == "claude-sonnet-5"))

    assert alias_model.provider_value == "sonnet"
    assert alias_model.metadata.selection_kind == :moving_alias
    assert alias_model.metadata.stability == :moving
    assert alias_model.label =~ "latest (sonnet)"

    assert pinned_model.provider_value == "claude-sonnet-5"
    assert pinned_model.metadata.selection_kind == :pinned_version
    assert pinned_model.metadata.stability == :pinned
    assert pinned_model.metadata.account_availability == :unverified
    assert pinned_model.label =~ "pinned (claude-sonnet-5)"

    assert {:error, error} =
             Capabilities.validate_selection(
               capabilities,
               :model,
               "claude-opus-4-5-removed"
             )

    assert error.code == :unsupported_selection
    assert error.requested == "claude-opus-4-5-removed"

    assert capabilities.source.metadata.model_catalog ==
             :installed_aliases_plus_documented_versions

    assert capabilities.source.raw.configuration == %{
             available_models: nil,
             configured_model_ids: []
           }

    modes = Map.new(capabilities.permission_modes, &{&1.id, &1.provider_value})
    assert modes["accept-edits"] == "acceptEdits"
    assert modes["bypass-permissions"] == "bypassPermissions"
    assert modes["manual"] == "manual"
  end

  test "Claude distinguishes curated fallback from a missing executable" do
    for fixture <- [:malformed, :empty] do
      assert {:ok, fallback} =
               ClaudeDiscovery.capabilities(
                 observed_at: @observed_at,
                 process_runner: CapabilityProcess,
                 env: [capability_fixture: fixture],
                 settings_files: [],
                 claude_environment: %{}
               )

      assert fallback.availability == :available
      assert fallback.source.kind == :curated
      assert Enum.any?(fallback.models, &(&1.id == "claude-opus-5"))

      assert Enum.map(fallback.permission_modes, & &1.id) ==
               ~w(manual accept-edits plan dont-ask bypass-permissions)
    end

    assert {:ok, unavailable} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :missing],
               settings_files: [],
               claude_environment: %{}
             )

    assert unavailable.availability == :unavailable
    assert unavailable.reason == {:executable_not_found, "claude"}
    assert unavailable.models == []
  end

  test "Claude exposes unfamiliar permission choices as display-only and fail-closed" do
    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :unknown_permission],
               settings_files: [],
               claude_environment: %{}
             )

    assert plan = Enum.find(capabilities.permission_modes, &(&1.id == "plan"))
    assert plan.availability == :available

    assert unfamiliar =
             Enum.find(capabilities.permission_modes, &(&1.id == "futureAutonomy"))

    assert unfamiliar.availability == :unknown
    assert unfamiliar.filesystem == :unknown
    assert unfamiliar.commands == :unknown
    assert unfamiliar.network == :unknown
    assert unfamiliar.confirmation == :required
    assert unfamiliar.metadata.unrecognized_provider_mode

    assert {:error, error} =
             Capabilities.validate_selection(
               capabilities,
               :permission_mode,
               "futureAutonomy"
             )

    assert error.code == :selection_unknown
  end

  test "Claude applies managed availableModels and exact configured model values without leaks" do
    settings = [
      %{
        scope: :user,
        contents:
          Jason.encode!(%{
            "availableModels" => ["opus"],
            "apiKeyHelper" => "super-secret-helper"
          })
      },
      %{
        scope: :managed,
        contents:
          Jason.encode!(%{
            "availableModels" => [
              "sonnet",
              "claude-sonnet-5",
              "claude-opus-4-8",
              "gateway/sonnet-stable"
            ],
            "modelOverrides" => %{
              "claude-opus-4-8" =>
                "arn:aws:bedrock:us-east-2:123456789012:inference-profile/opaque"
            },
            "env" => %{
              "ANTHROPIC_CUSTOM_MODEL_OPTION" => "gateway/sonnet-stable",
              "ANTHROPIC_CUSTOM_MODEL_OPTION_NAME" => "Team Sonnet",
              "ANTHROPIC_API_KEY" => "opaque-api-secret"
            }
          })
      }
    ]

    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :claude_live],
               settings_files: settings,
               claude_environment: %{}
             )

    assert Enum.map(capabilities.models, & &1.id) == [
             "sonnet",
             "claude-sonnet-5",
             "claude-opus-4-8",
             "gateway/sonnet-stable"
           ]

    custom = Enum.find(capabilities.models, &(&1.id == "gateway/sonnet-stable"))
    assert custom.provider_value == "gateway/sonnet-stable"
    assert custom.metadata.selection_kind == :configured
    assert custom.label == "Team Sonnet — configured (gateway/sonnet-stable)"
    assert capabilities.metadata.available_models_source == :managed

    encoded = inspect(capabilities)
    refute encoded =~ "super-secret-helper"
    refute encoded =~ "opaque-api-secret"
    refute encoded =~ "arn:aws:bedrock"
  end

  test "Claude fingerprints model override targets without exposing their raw values" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Stateagent.Repo)

    original_target =
      "arn:aws:bedrock:us-east-2:123456789012:inference-profile/original-private-target"

    changed_target =
      "arn:aws:bedrock:us-east-2:123456789012:inference-profile/changed-private-target"

    original = claude_override_capabilities(original_target)
    unchanged = claude_override_capabilities(original_target)
    changed = claude_override_capabilities(changed_target)

    original_model = Enum.find(original.models, &(&1.id == "claude-opus-4-8"))
    changed_model = Enum.find(changed.models, &(&1.id == "claude-opus-4-8"))

    assert %{algorithm: "sha256", revision: 1, value: original_identity} =
             original_model.metadata.provider_target_identity

    assert byte_size(original_identity) == 64

    refute original_model.metadata.provider_target_identity ==
             changed_model.metadata.provider_target_identity

    {:ok, requested} =
      RequestedSelections.new(
        model_id: "claude-opus-4-8",
        permission_mode_id: "plan"
      )

    assert {:ok, original_policy} =
             SelectionPolicy.resolve(ClaudeRunner, requested, capabilities: original)

    assert {:ok, unchanged_policy} =
             SelectionPolicy.resolve(ClaudeRunner, requested, capabilities: unchanged)

    assert {:ok, changed_policy} =
             SelectionPolicy.resolve(ClaudeRunner, requested, capabilities: changed)

    assert original_policy.semantic_fingerprint == unchanged_policy.semantic_fingerprint
    refute original_policy.semantic_fingerprint == changed_policy.semantic_fingerprint

    payload = SelectionPolicy.to_event_payload(original_policy)

    assert {:error, {:selection_preview_changed, _expected, preview_actual}} =
             SelectionPolicy.verify_expected(changed_policy, payload)

    event = %Stateagent.Events.Event{
      type: "session.started",
      payload: %{"selections" => payload}
    }

    assert {:ok, stored} = SelectionPolicy.load_session([event])

    assert {:error, {:selection_semantics_changed, restored_expected, restored_actual}} =
             SelectionPolicy.restore(ClaudeRunner, stored, capabilities: changed)

    assert restored_expected == original_policy.semantic_fingerprint
    assert restored_actual == changed_policy.semantic_fingerprint

    public_or_debug_values = [
      original,
      original.source.raw,
      original.source.metadata,
      original_model.metadata,
      payload,
      {:selection_preview_changed, payload, preview_actual},
      {:selection_semantics_changed, restored_expected, restored_actual}
    ]

    for value <- public_or_debug_values do
      encoded = inspect(value, limit: :infinity, printable_limit: :infinity)
      refute encoded =~ original_target
      refute encoded =~ changed_target
      refute encoded =~ "original-private-target"
      refute encoded =~ "changed-private-target"
    end
  end

  test "Claude loads project settings from the selected directory rather than process cwd" do
    root = Path.join(System.tmp_dir!(), "claude-directory-#{System.unique_integer([:positive])}")
    project = Path.join(root, "selected-project")
    home = Path.join(root, "home")
    File.mkdir_p!(Path.join(project, ".claude"))
    File.mkdir_p!(home)

    File.write!(
      Path.join([project, ".claude", "settings.json"]),
      Jason.encode!(%{"availableModels" => ["sonnet", "claude-sonnet-5"]})
    )

    on_exit(fn -> File.rm_rf!(root) end)

    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :claude_live],
               directory: project,
               claude_home: home,
               managed_settings_files: [],
               claude_environment: %{}
             )

    assert Enum.map(capabilities.models, & &1.id) == ["sonnet", "claude-sonnet-5"]
    assert capabilities.source.raw.configuration.available_models == ["sonnet", "claude-sonnet-5"]
  end

  defp claude_override_capabilities(provider_target) do
    settings = [
      %{
        scope: :managed,
        contents:
          Jason.encode!(%{
            "availableModels" => ["claude-opus-4-8"],
            "modelOverrides" => %{"claude-opus-4-8" => provider_target}
          })
      }
    ]

    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :claude_live],
               settings_files: settings,
               claude_environment: %{}
             )

    capabilities
  end

  test "Claude allowlists use structured family/version/full-id matching" do
    settings = [
      %{
        scope: :managed,
        contents:
          Jason.encode!(%{
            "availableModels" => [
              "claude-opus-4",
              "claude-sonnet-5",
              "gateway/custom-exact"
            ],
            "modelOverrides" => %{
              "claude-sonnet-5-arbitrary" => "opaque-provider-value"
            },
            "env" => %{
              "ANTHROPIC_CUSTOM_MODEL_OPTION" => "gateway/custom-exact"
            }
          })
      }
    ]

    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :claude_live],
               settings_files: settings,
               claude_environment: %{}
             )

    ids = Enum.map(capabilities.models, & &1.id)

    assert "claude-opus-4-8" in ids
    assert "claude-opus-4-7" in ids
    assert "claude-opus-4-6" in ids
    assert "claude-sonnet-5" in ids
    assert "gateway/custom-exact" in ids
    refute "claude-sonnet-5-arbitrary" in ids
    refute "claude-sonnet-4-6" in ids
  end

  test "Claude fails closed when an observable settings file is malformed" do
    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :claude_live],
               settings_files: [%{scope: :managed, contents: "not-json"}],
               claude_environment: %{}
             )

    assert capabilities.availability == :unknown
    assert capabilities.models == []

    assert capabilities.reason ==
             {:invalid_claude_settings, {:claude_settings_malformed, :managed, :invalid_json}}
  end

  test "Claude exposes no pinned catalog when the installed CLI version is unparseable" do
    assert {:ok, capabilities} =
             ClaudeDiscovery.capabilities(
               observed_at: @observed_at,
               process_runner: CapabilityProcess,
               env: [capability_fixture: :malformed_version],
               settings_files: [],
               claude_environment: %{}
             )

    assert capabilities.source.kind == :curated
    assert Enum.map(capabilities.models, & &1.id) == ~w(fable sonnet opus)
  end

  test "Codex normalizes app-server picker ids while preserving exact model values" do
    assert {:ok, capabilities} =
             CodexDiscovery.capabilities(
               observed_at: @observed_at,
               codex_probe: CapabilityCodexProbe,
               codex_fixture: :live
             )

    assert capabilities.source.kind == :discovered
    assert capabilities.source.version == "codex-cli/0.149.1"
    assert capabilities.source.raw.model_list["nextCursor"] == nil

    assert [current, previous] = capabilities.models
    assert current.id == "gpt-5.3-codex"
    assert current.provider_value == "gpt-5.3-codex-2026-08-01"
    assert previous.provider_value == "gpt-5.2-codex"
    assert capabilities.metadata.provider_defaults == %{model_id: "gpt-5.3-codex"}

    modes = Map.new(capabilities.permission_modes, &{&1.id, &1.provider_value})

    assert modes["workspace-write"] == %{
             sandbox: "workspace-write",
             approval_policy: "on-request"
           }

    assert modes["unrestricted"].bypass
  end

  test "Codex empty and malformed results use the curated fallback" do
    for fixture <- [:empty, :malformed, :failed] do
      assert {:ok, capabilities} =
               CodexDiscovery.capabilities(
                 observed_at: @observed_at,
                 codex_probe: CapabilityCodexProbe,
                 codex_fixture: fixture
               )

      assert capabilities.availability == :available
      assert capabilities.source.kind == :curated
      assert [%{id: "gpt-5.4", provider_value: "gpt-5.4"}] = capabilities.models
      refute Map.has_key?(capabilities.metadata, :provider_defaults)
    end
  end

  test "Codex reports a missing executable as unavailable" do
    assert {:ok, capabilities} =
             CodexDiscovery.capabilities(
               observed_at: @observed_at,
               codex_probe: CapabilityCodexProbe,
               codex_fixture: :missing
             )

    assert capabilities.availability == :unavailable
    assert capabilities.reason == {:executable_not_found, "codex"}
    assert capabilities.models == []
  end

  test "OpenCode discovers only the connected instance catalog" do
    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/config/providers" ->
          assert conn.query_string =~ "directory="

          Req.Test.json(conn, %{
            "version" => "1.18.23",
            "providers" => [
              %{
                "id" => "anthropic",
                "name" => "Anthropic",
                "apiKey" => "catalog-secret",
                "headers" => %{"authorization" => "Bearer catalog-secret"},
                "models" => %{
                  "claude-sonnet-4-5" => %{
                    "name" => "Claude Sonnet 4.5",
                    "accessToken" => "model-secret"
                  }
                }
              },
              %{
                "id" => "openrouter",
                "name" => "OpenRouter",
                "models" => [
                  %{"id" => "anthropic/claude-sonnet-4.5", "name" => "Claude via OpenRouter"}
                ]
              }
            ]
          })

        "/config" ->
          Req.Test.json(conn, %{
            "model" => "anthropic/claude-sonnet-4-5",
            "token" => "config-secret",
            "headers" => %{"x-api-key" => "config-secret"},
            "unrelated" => %{"theme" => "dark"}
          })
      end
    end)

    assert {:ok, capabilities} =
             OpenCodeDiscovery.capabilities(
               observed_at: @observed_at,
               directory: "/tmp/project",
               base_url: "http://opencode.test",
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert capabilities.provider_id == nil
    assert capabilities.source.kind == :discovered
    assert capabilities.source.version == "1.18.23"

    assert Enum.map(capabilities.models, & &1.id) == [
             "anthropic/claude-sonnet-4-5",
             "openrouter/anthropic/claude-sonnet-4.5"
           ]

    assert hd(capabilities.models).provider_value == %{
             "providerID" => "anthropic",
             "modelID" => "claude-sonnet-4-5"
           }

    assert capabilities.metadata.provider_defaults == %{
             model_id: "anthropic/claude-sonnet-4-5",
             permission_mode_id: "provider-managed"
           }

    assert capabilities.source.raw["config"] == %{
             "model" => "anthropic/claude-sonnet-4-5"
           }

    assert get_in(capabilities.source.raw, ["catalog", "providers", Access.at(0), "name"]) ==
             "Anthropic"

    refute inspect(capabilities.source.raw) =~ "catalog-secret"
    refute inspect(capabilities.source.raw) =~ "model-secret"
    refute inspect(capabilities.source.raw) =~ "config-secret"
    refute inspect(capabilities.source.raw) =~ "unrelated"
    refute inspect(hd(capabilities.models).metadata) =~ "model-secret"
  end

  test "OpenCode refuses to invent a multi-provider fallback" do
    stub_status(503, %{
      "error" => "server unavailable",
      "apiKey" => "fallback-secret",
      "headers" => %{"authorization" => "Bearer fallback-secret"}
    })

    assert {:ok, capabilities} =
             OpenCodeDiscovery.capabilities(
               observed_at: @observed_at,
               base_url: "http://opencode.test",
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert capabilities.availability == :unknown
    assert capabilities.source.kind == :curated
    assert capabilities.models == []
    assert capabilities.metadata.recovery == :start_or_connect_opencode

    assert capabilities.reason ==
             {:instance_catalog_unavailable,
              {:http_error, 503, %{"error" => "server unavailable"}}}

    assert capabilities.source.raw == %{"error" => "server unavailable"}
    refute inspect(capabilities.source.raw) =~ "fallback-secret"
  end

  test "OpenCode treats empty and malformed instance catalogs as unknown" do
    for body <- [%{"providers" => []}, %{"models" => []}, %{"providers" => [%{"id" => "x"}]}] do
      Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, body) end)

      assert {:ok, capabilities} =
               OpenCodeDiscovery.capabilities(
                 observed_at: @observed_at,
                 base_url: "http://opencode.test",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert capabilities.availability == :unknown
      assert capabilities.source.kind == :curated
      assert capabilities.models == []
    end
  end

  defp native_live_snapshot do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"data" => [%{"id" => "configured/model"}]})
    end)

    {:ok, capabilities} =
      NativeDiscovery.capabilities(
        observed_at: @observed_at,
        default_model: "configured/model",
        req_options: [plug: {Req.Test, __MODULE__}]
      )

    capabilities
  end

  defp stub_status(status, body) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end)
  end
end
