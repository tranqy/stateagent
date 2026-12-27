defmodule Stateagent.Delegation.EventsTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{
    CapabilityProfile,
    Events,
    HarnessIdentity,
    Preference,
    TaskRequirements
  }

  alias Stateagent.Events, as: EventSpine

  test "routes through Router, preserves every evaluation, and folds a completed child" do
    {:ok, requirements} = TaskRequirements.new(hard: %{tools: [:shell]})

    {:ok, preference} =
      Preference.new(scope: :dispatch, scope_id: "dispatch-1", preferred: %{"ready" => []})

    {:ok, context} =
      Events.requested("parent-session", %{
        delegation_id: "delegation-1",
        parent: %{session_id: "parent-session", run_id: "parent-run"},
        child: %{session_id: "child-session", run_id: "child-run"},
        requested: %{harness_id: "requested", model_id: "requested-model"},
        policy_source: %{scope: "dispatch", scope_id: "dispatch-1"},
        rationale: %{reason: "parallel research"}
      })

    {:ok, result, context} =
      Events.route(
        context,
        [profile("rejected", tools: [:files]), profile("ready")],
        requirements,
        [preference]
      )

    assert result.selection == %{harness_id: "ready", model_id: nil}
    {:ok, context} = Events.user_decided(context, %{outcome: :accepted, actor: "operator"})
    {:ok, context} = Events.launched(context, %{handle: "future-child-handle"})

    {:ok, context} =
      Events.progressed(context, %{
        percent: 50,
        raw: %{"authorization" => "hidden", "line" => "halfway"}
      })

    {:ok, _context} = Events.completed(context, %{result: %{summary: "done"}})

    events = EventSpine.list_session("parent-session")

    assert Enum.map(events, & &1.type) == [
             "delegation.requested",
             "delegation.candidate_evaluated",
             "delegation.candidate_evaluated",
             "delegation.selected",
             "delegation.user_decided",
             "delegation.launched",
             "delegation.progressed",
             "delegation.completed"
           ]

    assert Enum.all?(Enum.drop(events, 1), &(&1.correlation_id == hd(events).correlation_id))
    assert Enum.at(events, 6).payload["adapter_wire"]["raw"]["authorization"] == "[REDACTED]"

    folded = Events.fold(events)
    node = folded.delegations["delegation-1"]
    assert node.status == :completed
    assert node.requested == %{"harness_id" => "requested", "model_id" => "requested-model"}
    assert node.selection["effective"] == %{"harness_id" => "ready", "model_id" => nil}
    assert length(node.candidates) == 2
  end

  test "fold preserves each terminal failure without executing a child" do
    for {id, terminal, expected} <- [
          {"cancel", :cancelled, :cancelled},
          {"failure", :failed, :failed}
        ] do
      {:ok, context} = Events.requested("terminal-#{id}", %{delegation_id: id})
      {:ok, _context} = apply(Events, terminal, [context, %{reason: id}])
      node = Events.fold(EventSpine.list_session("terminal-#{id}")).delegations[id]
      assert node.status == expected
      assert [%{"reason" => ^id}] = node.lifecycle
    end
  end

  test "fold ignores a lifecycle event whose request is missing" do
    session = "orphan-#{System.unique_integer([:positive])}"

    {:ok, _} =
      EventSpine.emit(session, "delegation.launched", %{
        "delegation_id" => "orphan",
        "child" => %{"session_id" => "x"}
      })

    assert %{delegations: delegations, roots: []} = Events.fold(EventSpine.list_session(session))
    assert delegations == %{}
  end

  defp profile(id, attrs \\ []) do
    {:ok, identity} = HarnessIdentity.new(id: id, kind: :external, label: id)

    {:ok, profile} =
      CapabilityProfile.new(
        Keyword.merge(
          [
            identity: identity,
            availability: :available,
            tools: [:shell],
            task_categories: [],
            model_features: [],
            workspace: %{},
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
