defmodule Stateagent.Delegation.TaskRequirementsTest do
  use ExUnit.Case, async: true

  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity, TaskRequirements}
  alias Stateagent.Runner.Capabilities

  test "one normalized shape supports native and external fixtures" do
    for {id, kind} <- [
          {"native", :native},
          {"claude", :external},
          {"codex", :external},
          {"opencode", :external},
          {"future", :custom}
        ] do
      assert {:ok, identity} = HarnessIdentity.new(id: id, kind: kind, label: String.upcase(id))

      assert {:ok, %CapabilityProfile{identity: ^identity, tools: tools}} =
               CapabilityProfile.new(
                 identity: identity,
                 availability: :available,
                 tools: [:shell, :files],
                 task_categories: [:coding],
                 model_features: [:tool_calls],
                 context: %{tokens: 32_000},
                 workspace: %{isolated: true},
                 permissions: %{network: :prompt},
                 continuation: %{supported: true},
                 concurrency: %{max_children: 2},
                 hints: %{latency: :interactive}
               )

      assert MapSet.member?(tools, :shell)
    end
  end

  test "requirements reject unavailable data and deterministically score soft matches" do
    profile = profile(:available)

    assert {:ok, requirements} =
             TaskRequirements.new(
               hard: %{tools: [:shell], continuation: %{supported: true}},
               soft: %{model_features: [:vision], workspace: %{isolated: true}}
             )

    assert %{compatible?: true, score: 1, unmet_hard: [], met_soft: [:workspace]} =
             TaskRequirements.match(profile, requirements)

    assert %{compatible?: false, unmet_hard: [:continuation, :tools]} =
             TaskRequirements.match(%{profile | availability: :stale}, requirements)
  end

  test "projection consumes existing runner discovery without copying opaque model values" do
    assert {:ok, identity} = HarnessIdentity.new(id: "codex", kind: :external, label: "Codex")

    source = %Stateagent.Runner.Capabilities.Source{
      kind: :curated,
      observed_at: DateTime.utc_now(),
      metadata: %{}
    }

    snapshot = %Capabilities{
      runner_id: "codex",
      availability: :available,
      source: source,
      models: [],
      permission_modes: []
    }

    assert {:ok, profile} =
             CapabilityProfile.from_runner_capabilities(identity, snapshot, %{tools: [:shell]})

    assert profile.metadata.runner_id == "codex"
    refute Map.has_key?(profile.metadata, :provider_value)
  end

  defp profile(state) do
    {:ok, identity} = HarnessIdentity.new(id: "native", kind: :native, label: "Native")

    {:ok, profile} =
      CapabilityProfile.new(
        identity: identity,
        availability: state,
        tools: [:shell],
        task_categories: [:coding],
        model_features: [],
        workspace: %{isolated: true},
        continuation: %{supported: true},
        context: %{},
        permissions: %{},
        concurrency: %{}
      )

    profile
  end
end
