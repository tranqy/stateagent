defmodule Stateagent.Delegation.RouterTest do
  use ExUnit.Case, async: true

  alias Stateagent.Delegation.{
    CapabilityProfile,
    HarnessIdentity,
    Preference,
    Router,
    TaskRequirements
  }

  test "table-driven routing filters mismatches and returns a deterministic complete rationale" do
    requirements!(hard: %{tools: [:shell]}, soft: %{workspace: %{isolated: true}})
    |> then(fn requirements ->
      cases = [
        {"capability mismatch", [profile("safe", tools: [:files]), profile("ready")], [],
         :selected, %{harness_id: "ready", model_id: nil}, "safe", [:requirements_unmet]},
        {"stale data", [profile("stale", availability: :stale), profile("ready")], [], :selected,
         %{harness_id: "ready", model_id: nil}, "stale", [:requirements_unmet, :unavailable]},
        {"no candidate", [profile("safe", tools: [:files])], [], :no_candidate, nil, "safe",
         [:requirements_unmet]}
      ]

      for {_name, profiles, preferences, outcome, selection, rejected, reasons} <- cases do
        assert {:ok, result} = Router.select(profiles, requirements, preferences)
        assert result.outcome == outcome
        assert result.selection == selection

        evaluation = Enum.find(result.candidates, &(&1.harness_id == rejected))
        assert evaluation.eligible? == false
        assert evaluation.exclusion_reasons == reasons
      end
    end)
  end

  test "an explicit preference outranks heuristic scores and disallowed candidates never return" do
    requirements = requirements!(soft: %{workspace: %{isolated: true}})

    global =
      preference(scope: :global, preferred: %{"slow" => []}, disallowed: %{"blocked" => []})

    assert {:ok, result} =
             Router.select(
               [profile("fast", hints: %{speed: :high}), profile("slow"), profile("blocked")],
               requirements,
               [global]
             )

    assert %{outcome: :selected, selection: %{harness_id: "slow", model_id: nil}} = result
    blocked = Enum.find(result.candidates, &(&1.harness_id == "blocked"))
    assert blocked.exclusion_reasons == [:disallowed]

    dispatch = preference(scope: :dispatch, scope_id: "dispatch-1", forced: %{"fast" => []})
    global_prefer_slow = preference(scope: :global, preferred: %{"slow" => []})

    assert {:ok, %{selection: %{harness_id: "fast"}}} =
             Router.select([profile("fast"), profile("slow")], requirements, [
               global_prefer_slow,
               dispatch
             ])
  end

  test "ties, policy ask-first, and allowed model fallback have structured outcomes" do
    requirements = requirements!()
    profiles = [profile("alpha"), profile("beta")]

    assert {:ok, %{outcome: :ask_first, rationale: %{code: :ambiguous, choices: choices}}} =
             Router.select(profiles, requirements)

    assert choices == [
             %{harness_id: "alpha", model_id: nil},
             %{harness_id: "beta", model_id: nil}
           ]

    ask_first = preference(scope: :global, routing_mode: :ask_first)

    assert {:ok, %{outcome: :ask_first, rationale: %{code: :policy_ask_first}}} =
             Router.select([profile("alpha")], requirements, [ask_first])

    disallow_fast = preference(scope: :global, disallowed: %{"alpha" => ["fast"]})

    assert {:ok, %{outcome: :selected, selection: %{harness_id: "alpha", model_id: "balanced"}}} =
             Router.select(
               [profile("alpha"), profile("beta", model_features: [])],
               requirements,
               [disallow_fast],
               models: %{"alpha" => ["fast", "balanced"], "beta" => ["fallback"]}
             )
  end

  defp requirements!(attrs \\ []) do
    assert {:ok, requirements} = TaskRequirements.new(attrs)
    requirements
  end

  defp preference(attrs) do
    assert {:ok, preference} = Preference.new(attrs)
    preference
  end

  defp profile(id, attrs \\ []) do
    assert {:ok, identity} = HarnessIdentity.new(id: id, kind: :external, label: id)

    assert {:ok, profile} =
             CapabilityProfile.new(
               Keyword.merge(
                 [
                   identity: identity,
                   availability: :available,
                   tools: [:shell],
                   task_categories: [:coding],
                   model_features: [:tool_calls],
                   workspace: %{isolated: true},
                   context: %{},
                   permissions: %{},
                   continuation: %{},
                   concurrency: %{},
                   hints: %{}
                 ],
                 attrs
               )
             )

    profile
  end
end
