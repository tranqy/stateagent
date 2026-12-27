defmodule Stateagent.Delegation.CapabilitySnapshotTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent
  alias Stateagent.Delegation.CapabilitySnapshot
  alias Stateagent.Events
  alias Stateagent.Test.ObservatoryCapabilityCatalog

  setup do
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    :ok
  end

  test "projects one public snapshot without provider values or raw discovery data" do
    Application.put_env(:stateagent, :observatory_capability_test,
      results: %{
        "codex" => {:ok, ObservatoryCapabilityCatalog.stale("codex")},
        "opencode" => {:error, "unauthorized with secret-token"}
      }
    )

    on_exit(fn -> Application.delete_env(:stateagent, :observatory_capability_test) end)

    assert {:ok, snapshot} =
             CapabilitySnapshot.resolve(capability_loader: ObservatoryCapabilityCatalog)

    assert Enum.find(snapshot.profiles, &(&1.identity.id == "claude")).availability == :available
    assert Enum.find(snapshot.profiles, &(&1.identity.id == "codex")).availability == :stale

    assert snapshot.models["claude"] == ["claude/alpha", "claude/beta"]
    assert snapshot.models["codex"] == []
    assert snapshot.models["opencode"] == []

    claude = Enum.find(snapshot.profiles, &(&1.identity.id == "claude"))
    permission_ids = Enum.map(claude.permissions["modes"], & &1["id"])
    assert permission_ids == ["plan", "accept-edits"]

    encoded = Jason.encode!(snapshot.evidence)
    refute encoded =~ "provider_value"
    refute encoded =~ "secret_provider_catalog"
    refute encoded =~ "secret-token"

    assert {:ok, restored} = CapabilitySnapshot.restore(snapshot.evidence)
    assert restored.fingerprint == snapshot.fingerprint
    assert restored.profiles == snapshot.profiles
    assert restored.models == snapshot.models

    tampered = put_in(snapshot.evidence, ["models", "claude"], ["claude/invented"])

    assert {:error, :invalid_delegation_capability_evidence} =
             CapabilitySnapshot.restore(tampered)
  end

  test "public profile feature sets survive evidence restoration" do
    {:ok, identity} =
      Stateagent.Delegation.HarnessIdentity.new(
        id: "fixture",
        kind: :custom,
        label: "Fixture"
      )

    {:ok, profile} =
      Stateagent.Delegation.CapabilityProfile.new(
        identity: identity,
        availability: :available,
        tools: [:shell, :files],
        task_categories: [:coding],
        model_features: [:tool_calls]
      )

    assert {:ok, snapshot} = CapabilitySnapshot.from_public([profile], %{"fixture" => ["m1"]})
    assert {:ok, restored} = CapabilitySnapshot.restore(snapshot.evidence)
    assert restored.profiles == snapshot.profiles
  end

  test "public model catalogs reject unowned, blank, and duplicate identifiers" do
    {:ok, identity} =
      Stateagent.Delegation.HarnessIdentity.new(
        id: "fixture",
        kind: :custom,
        label: "Fixture"
      )

    {:ok, profile} =
      Stateagent.Delegation.CapabilityProfile.new(
        identity: identity,
        availability: :available
      )

    for models <- [
          %{"other" => ["m1"]},
          %{"fixture" => [""]},
          %{"fixture" => ["m1", "m1"]}
        ] do
      assert {:error, :invalid_delegation_capabilities} =
               CapabilitySnapshot.from_public([profile], models)
    end
  end

  test "a normal Agent start freezes delegation candidates without manual injection" do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      Stateagent.LLMStubs.respond(conn, %{}, %{
        "id" => "capability-session",
        "object" => "chat.completion",
        "model" => "test",
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => %{"role" => "assistant", "content" => "done"}
          }
        ]
      })
    end)

    session_id = Agent.generate_session_id()

    opts = [
      session_id: session_id,
      capability_loader: ObservatoryCapabilityCatalog,
      stream: false
    ]

    opts =
      case Agent.start_session("inspect capabilities", opts) do
        {:error, {:permission_acknowledgement_required, acknowledgement}} ->
          Keyword.put(opts, :permission_acknowledgement, acknowledgement)

        other ->
          flunk("expected acknowledgement preflight, got: #{inspect(other)}")
      end

    :ok = Events.subscribe_session(session_id)
    assert {:ok, ^session_id} = Agent.start_session("inspect capabilities", opts)

    assert_receive {:stateagent_event,
                    %{type: "session.started", payload: %{"delegation_capabilities" => evidence}}},
                   1_000

    assert Enum.any?(evidence["profiles"], &(&1["id"] == "claude"))
    assert evidence["models"]["codex"] == ["codex/alpha", "codex/beta"]
    assert is_binary(evidence["fingerprint"])
    assert :ok = Agent.cancel(session_id)
  end
end
