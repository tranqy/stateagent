defmodule Stateagent.Delegation.PreferencesTest do
  use ExUnit.Case, async: true

  alias Stateagent.Delegation.{Preference, Preferences}

  test "precedence is explicit and a prohibition cannot be overridden" do
    global = preference(scope: :global, disallowed: %{"codex" => []}, routing_mode: :ask_first)
    project = preference(scope: :project, scope_id: "7", preferred: %{"claude" => ["fast"]})
    session = preference(scope: :session, scope_id: "s-1", forced: %{"codex" => ["best"]})
    dispatch = preference(scope: :dispatch, scope_id: "d-1", routing_mode: :automatic)

    assert {:ok, effective} = Preferences.effective([dispatch, session, project, global])
    assert effective.routing_mode == :ask_first
    assert effective.disallowed == %{"codex" => []}
    assert effective.forced == %{}
    assert effective.preferred == %{"claude" => ["fast"]}
  end

  test "manual mode and soft priority cannot be broadened by a narrower automatic request" do
    global = preference(scope: :global, routing_mode: :manual_only, priorities: %{cost: :high})

    dispatch =
      preference(
        scope: :dispatch,
        scope_id: "d-1",
        routing_mode: :automatic,
        priorities: %{quality: :high}
      )

    assert {:ok,
            %{routing_mode: :manual_only, priorities: %{"cost" => :high, "quality" => :high}}} =
             Preferences.effective([global, dispatch])
  end

  test "model prohibitions accumulate across scopes and whole-harness prohibition wins" do
    global =
      preference(scope: :global, disallowed: %{"codex" => ["codex/model-a"]})

    project =
      preference(
        scope: :project,
        scope_id: "7",
        disallowed: %{"codex" => ["codex/model-b"]}
      )

    assert {:ok, effective} = Preferences.effective([project, global])

    assert effective.disallowed == %{
             "codex" => ["codex/model-a", "codex/model-b"]
           }

    dispatch =
      preference(
        scope: :dispatch,
        scope_id: "d-1",
        disallowed: %{"codex" => []}
      )

    assert {:ok, effective} = Preferences.effective([dispatch, project, global])
    assert effective.disallowed == %{"codex" => []}
  end

  test "contradictory and stale preferences fail clearly" do
    assert {:error, {:contradictory_preference, :forced_disallowed, ["codex"]}} =
             Preference.new(
               scope: :session,
               scope_id: "s-1",
               forced: %{"codex" => []},
               disallowed: %{"codex" => []}
             )

    preference = preference(scope: :global, preferred: %{"missing" => []})

    assert {:error, :unknown_harness_preference} =
             Preferences.effective([preference], [profile("codex")])
  end

  test "event restoration reproduces the last valid scope values and rejects invalid durable state" do
    session = preference(scope: :session, scope_id: "s-1", avoided: %{"codex" => []})
    dispatch = preference(scope: :dispatch, scope_id: "d-1", forced: %{"claude" => []})
    events = [event(session), event(dispatch)]

    assert {:ok, %{session: ^session, dispatch: ^dispatch}} = Preferences.fold(events)

    assert {:error, {:invalid_preference_event, _}} =
             Preferences.fold([
               %{
                 type: "delegation.preference",
                 payload: %{"preference" => %{"scope" => "session"}}
               }
             ])
  end

  test "persona soft signals rank between project and session" do
    project =
      preference(scope: :project, scope_id: "7", preferred: %{"codex" => ["project-model"]})

    persona =
      preference(scope: :persona, scope_id: "p-1", preferred: %{"codex" => ["persona-model"]})

    session =
      preference(scope: :session, scope_id: "s-1", preferred: %{"codex" => ["session-model"]})

    dispatch =
      preference(scope: :dispatch, scope_id: "d-1", preferred: %{"codex" => ["dispatch-model"]})

    assert {:ok, effective} = Preferences.effective([dispatch, session, persona, project])
    assert effective.preferred == %{"codex" => ["dispatch-model"]}

    assert {:ok, effective} = Preferences.effective([session, persona, project])
    assert effective.preferred == %{"codex" => ["session-model"]}

    assert {:ok, effective} = Preferences.effective([persona, project])
    assert effective.preferred == %{"codex" => ["persona-model"]}
  end

  test "persona soft signals merge alongside other scopes and routing modes stay restrictive" do
    project =
      preference(
        scope: :project,
        scope_id: "7",
        routing_mode: :automatic,
        priorities: %{cost: :high}
      )

    persona =
      preference(
        scope: :persona,
        scope_id: "p-1",
        routing_mode: :manual_only,
        preferred: %{"claude" => ["fast"]},
        avoided: %{"codex" => []},
        priorities: %{quality: :high}
      )

    session = preference(scope: :session, scope_id: "s-1", routing_mode: :automatic)

    assert {:ok,
            %{
              routing_mode: :manual_only,
              preferred: %{"claude" => ["fast"]},
              avoided: %{"codex" => []},
              priorities: %{"cost" => :high, "quality" => :high}
            }} =
             Preferences.effective([session, persona, project])
  end

  test "an operator session choice outranks persona soft signals on the same target" do
    persona =
      preference(
        scope: :persona,
        scope_id: "p-1",
        avoided: %{"codex" => []},
        priorities: %{speed: :high}
      )

    session =
      preference(
        scope: :session,
        scope_id: "s-1",
        avoided: %{"claude" => []},
        priorities: %{speed: :normal}
      )

    assert {:ok, effective} = Preferences.effective([session, persona])
    assert effective.avoided == %{"codex" => [], "claude" => []}
    assert effective.priorities == %{"speed" => :normal}
  end

  test "personas carry soft signals only: forced and disallowed are rejected" do
    assert {:error, {:persona_soft_signals_only, [:forced]}} =
             Preference.new(
               scope: :persona,
               scope_id: "p-1",
               forced: %{"codex" => []}
             )

    assert {:error, {:persona_soft_signals_only, [:disallowed]}} =
             Preference.new(
               scope: :persona,
               scope_id: "p-1",
               disallowed: %{"codex" => ["codex/model-a"]}
             )

    assert {:error, {:persona_soft_signals_only, [:forced, :disallowed]}} =
             Preference.new(
               scope: :persona,
               scope_id: "p-1",
               forced: %{"codex" => []},
               disallowed: %{"claude" => []}
             )

    assert {:ok, _} = Preference.new(scope: :persona, scope_id: "p-1", routing_mode: :ask_first)
  end

  test "disallowed still accumulates when a persona preference is in the chain" do
    global = preference(scope: :global, disallowed: %{"codex" => ["codex/model-a"]})

    persona =
      preference(
        scope: :persona,
        scope_id: "p-1",
        routing_mode: :automatic,
        preferred: %{"claude" => []}
      )

    session =
      preference(scope: :session, scope_id: "s-1", disallowed: %{"codex" => ["codex/model-b"]})

    assert {:ok, effective} = Preferences.effective([session, persona, global])

    assert effective.disallowed == %{"codex" => ["codex/model-a", "codex/model-b"]}
    assert effective.forced == %{}
    assert effective.preferred == %{"claude" => []}
  end

  defp preference(attrs) do
    assert {:ok, preference} = Preference.new(attrs)
    preference
  end

  defp profile(id), do: %{identity: %{id: id}}

  defp event(preference),
    do: %{
      type: "delegation.preference",
      payload: %{"preference" => Preference.to_map(preference)}
    }
end
