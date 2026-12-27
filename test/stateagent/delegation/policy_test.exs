defmodule Stateagent.Delegation.PolicyTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{
    CapabilityProfile,
    HarnessIdentity,
    Policy,
    Preference,
    Preferences
  }

  alias Stateagent.Events
  alias Stateagent.Workspaces.Workspace

  test "loads durable global and active-project preferences automatically" do
    global = preference(:global, nil, preferred: %{"claude" => []})
    project = preference(:project, "42", forced: %{"codex" => []})
    assert {:ok, ^global} = Preferences.put(global)
    assert {:ok, ^project} = Preferences.put(project)

    assert {:ok, snapshot} =
             Policy.load(
               "policy-project",
               workspace("policy-project", 42),
               "dispatch",
               [],
               profiles()
             )

    assert snapshot.effective.forced == %{"codex" => []}
    assert snapshot.effective.preferred == %{"claude" => []}
    assert Enum.map(snapshot.source["sources"], & &1["scope"]) == ["global", "project"]
  end

  test "restores session and dispatch events with precedence and dominant prohibitions" do
    session_id = "policy-events"
    assert {:ok, _} = Preferences.put(preference(:global, nil, disallowed: %{"codex" => ["a"]}))

    session = preference(:session, session_id, forced: %{"codex" => ["b"]})
    dispatch = preference(:dispatch, "dispatch-1", disallowed: %{"codex" => ["c"]})
    assert {:ok, session_event} = Preferences.record(session_id, session)
    assert {:ok, dispatch_event} = Preferences.record(session_id, dispatch)

    override = preference(:dispatch, "call", preferred: %{"claude" => []})

    assert {:ok, snapshot} =
             Policy.load(session_id, nil, "dispatch-1", [override], profiles())

    assert snapshot.effective.disallowed == %{"codex" => ["a", "c"]}
    assert snapshot.effective.forced == %{}
    assert snapshot.effective.preferred == %{"claude" => []}

    sources = snapshot.source["sources"]
    assert Enum.at(sources, 1)["event_id"] == session_event.event_id
    assert Enum.at(sources, 2)["event_id"] == dispatch_event.event_id
    assert List.last(sources)["event_id"] == nil
  end

  test "fails closed on invalid durable or replayed preference data" do
    Repo.insert!(%Stateagent.Delegation.PreferenceRecord{
      scope: "global",
      scope_id: "global",
      policy: %{"scope" => "global", "disallowed" => "invalid"}
    })

    assert {:error, {:invalid_preference, :choices, "invalid"}} =
             Policy.load("invalid-durable", nil, "dispatch", [], profiles())

    Repo.delete_all(Stateagent.Delegation.PreferenceRecord)

    assert {:ok, _} =
             Events.emit("invalid-event", "delegation.preference", %{
               "schema_version" => 1,
               "preference" => %{"scope" => "session"}
             })

    assert {:error, {:invalid_preference_event, _reason}} =
             Policy.load("invalid-event", nil, "dispatch", [], profiles())
  end

  test "restart/replay produces the same effective snapshot and fingerprint" do
    session_id = "policy-replay"
    assert {:ok, _} = Preferences.put(preference(:global, nil, routing_mode: :ask_first))

    assert {:ok, _} =
             Preferences.record(
               session_id,
               preference(:session, session_id, avoided: %{"codex" => []})
             )

    assert {:ok, first} = Policy.load(session_id, nil, "dispatch-a", [], profiles())
    assert {:ok, restored} = Policy.load(session_id, nil, "dispatch-a", [], profiles())

    assert restored == first
    assert first.source["fingerprint"] =~ ~r/^[0-9a-f]{64}$/
  end

  test "a one-shot dispatch preference does not leak into the next dispatch" do
    session_id = "policy-one-shot"

    assert {:ok, _} =
             Preferences.record(
               session_id,
               preference(:dispatch, "dispatch-a", forced: %{"codex" => []})
             )

    assert {:ok, dispatch_a} = Policy.load(session_id, nil, "dispatch-a", [], profiles())
    assert dispatch_a.effective.forced == %{"codex" => []}

    assert {:ok, replayed_a} = Policy.load(session_id, nil, "dispatch-a", [], profiles())
    assert replayed_a == dispatch_a

    assert {:ok, dispatch_b} = Policy.load(session_id, nil, "dispatch-b", [], profiles())
    assert dispatch_b.effective.forced == %{}
    assert dispatch_b.source["fingerprint"] != dispatch_a.source["fingerprint"]
    assert dispatch_b.source["sources"] == []
  end

  test "loads the durable persona preference ranked between project and session" do
    project = preference(:project, "42", preferred: %{"codex" => ["project-model"]})

    persona =
      preference(:persona, "persona-1",
        preferred: %{"codex" => ["persona-model"], "claude" => []}
      )

    session = preference(:session, "policy-persona", preferred: %{"codex" => ["session-model"]})

    assert {:ok, ^project} = Preferences.put(project)
    assert {:ok, ^persona} = Preferences.put(persona)
    assert {:ok, persona_record} = Preferences.get(:persona, "persona-1")
    assert persona_record == persona

    assert {:ok, session_event} = Preferences.record("policy-persona", session)

    assert {:ok, snapshot} =
             Policy.load(
               "policy-persona",
               workspace("policy-persona", 42),
               "dispatch",
               [],
               profiles(),
               "persona-1"
             )

    assert snapshot.effective.preferred == %{"codex" => ["session-model"], "claude" => []}

    assert Enum.map(snapshot.source["sources"], & &1["scope"]) == [
             "project",
             "persona",
             "session"
           ]

    assert List.last(snapshot.source["sources"])["event_id"] == session_event.event_id
  end

  test "persona soft signals cannot be overridden into hard signals and never block operator prohibitions" do
    assert {:ok, _} =
             Preferences.put(
               preference(:global, nil, disallowed: %{"codex" => ["codex/model-a"]})
             )

    assert {:ok, _} =
             Preferences.put(
               preference(:persona, "persona-2",
                 preferred: %{"codex" => ["codex/model-a"]},
                 routing_mode: :automatic
               )
             )

    dispatch = preference(:dispatch, "dispatch-1", preferred: %{"codex" => ["codex/model-a"]})

    assert {:ok, snapshot} =
             Policy.load("policy-soft", nil, "dispatch-1", [dispatch], profiles(), "persona-2")

    assert snapshot.effective.forced == %{}
    assert snapshot.effective.disallowed == %{"codex" => ["codex/model-a"]}

    # the operator's prohibition dominates: persona and dispatch preferred
    # hints for the prohibited harness are dropped entirely
    assert snapshot.effective.preferred == %{}
  end

  test "a session without a persona contributes no persona-scoped signals" do
    assert {:ok, _} =
             Preferences.put(preference(:persona, "persona-3", preferred: %{"claude" => []}))

    assert {:ok, snapshot} =
             Policy.load("policy-no-persona", nil, "dispatch", [], profiles(), nil)

    assert snapshot.source["sources"] == []

    assert {:ok, snapshot} =
             Policy.load("policy-no-persona", nil, "dispatch", [], profiles(), "persona-3")

    assert snapshot.effective.preferred == %{"claude" => []}
  end

  defp preference(scope, scope_id, attrs) do
    assert {:ok, preference} =
             Preference.new(Keyword.merge([scope: scope, scope_id: scope_id], attrs))

    preference
  end

  defp profiles, do: Enum.map(~w(claude codex), &profile/1)

  defp profile(id) do
    assert {:ok, identity} = HarnessIdentity.new(id: id, kind: :external, label: id)
    assert {:ok, profile} = CapabilityProfile.new(identity: identity, availability: :available)
    profile
  end

  defp workspace(session_id, project_id) do
    %Workspace{
      session_id: session_id,
      kind: :project,
      path: System.tmp_dir!(),
      project_id: project_id
    }
  end
end
