defmodule StateagentWeb.Observatory.SessionStateTest do
  use Stateagent.DataCase, async: false

  import Stateagent.EventsFixtures

  alias Stateagent.Events
  alias Stateagent.Events.Sessions
  alias Stateagent.Events.Transcript
  alias StateagentWeb.Observatory.SessionState

  @doc """
  The session page folds broadcast events incrementally. These tests pin
  the incremental fold to the canonical full-log folds: for a seeded log,
  init/2 must equal refolding every event one at a time from scratch, and
  event/2 applied to a prefix must equal the full fold.
  """
  describe "incremental fold equivalence" do
    test "init/2 matches the canonical transcript and stats folds" do
      session_id = seed_completed_session()
      events = Events.list_session(session_id)

      state = SessionState.init(session_id, events)

      assert SessionState.transcript_items(state) == Transcript.fold(events)
      assert SessionState.state(state) == Sessions.state(events)

      stats = Sessions.stats(events)
      assert state.stats.input_tokens == stats.input_tokens
      assert state.stats.output_tokens == stats.output_tokens
      assert state.stats.turns == stats.turns
      assert state.stats.rounds == stats.rounds
      assert state.stats.per_turn == stats.per_turn
      assert state.stats.tool_calls == stats.tool_calls
      assert state.stats.event_count == stats.event_count
      assert state.stats.duration_ms == stats.duration_ms

      assert state.max_id == List.last(events).id
      assert state.has_events?
      assert state.summary.event_count == stats.event_count
    end

    test "folding a prefix then the broadcast tail equals the full fold" do
      session_id = seed_completed_session()
      events = Events.list_session(session_id)
      {prefix, tail} = Enum.split(events, 3)

      # Fold the prefix as history, then the tail as if each row arrived
      # as a broadcast.
      state = SessionState.init(session_id, prefix)
      {state, _changes} = SessionState.apply_events(state, tail)

      full = SessionState.init(session_id, events)

      assert SessionState.transcript_items(state) == SessionState.transcript_items(full)
      assert state.stats == full.stats
      assert state.max_id == full.max_id
      assert SessionState.state(state) == SessionState.state(full)
    end

    test "live folding tracks live token broadcasts before their rows persist" do
      session_id = seed_running_session()
      events = Events.list_session(session_id)

      state = SessionState.init(session_id, events)

      # A batched token broadcast: no persisted id yet, counters still move.
      token = %Events.Event{
        id: nil,
        session_id: session_id,
        type: "llm.token",
        payload: %{"raw" => %{"delta" => "he"}},
        at: DateTime.utc_now(),
        event_id: Ecto.UUID.generate()
      }

      {state, changes} = SessionState.event(state, token)

      # Tokens carry no transcript content.
      assert changes == []
      assert state.summary.event_count == length(events) + 1
      assert state.max_id == List.last(events).id
    end
  end

  describe "per-view folds" do
    test "paused sessions surface the round-pause payload and state" do
      session_id = unique_session_id()

      events = [
        {"session.started", %{"prompt" => "pause me"}},
        {"turn.started", %{"turn" => 1}},
        {"turn.paused", %{"reason" => "max_turns_exceeded", "rounds_used" => 2, "turn" => 1}}
      ]

      state =
        Enum.reduce(events, SessionState.init(session_id, []), fn {type, payload}, state ->
          event = emit!(session_id, type, payload)
          elem(SessionState.event(state, event), 0)
        end)

      assert SessionState.state(state) == :paused

      assert state.round_pause == %{
               "reason" => "max_turns_exceeded",
               "rounds_used" => 2,
               "turn" => 1
             }
    end

    test "workspace and selection folds track their events" do
      session_id = unique_session_id()
      state = SessionState.init(session_id, [])

      {:ok, _} = Events.emit(session_id, "session.started", %{"prompt" => "wired"})
      state = fold_live(state, session_id)

      workspace = Path.join(Stateagent.Repository.temporary_root(), session_id)
      File.mkdir_p!(workspace)

      {:ok, _} =
        Events.emit(session_id, "workspace.resolved", %{
          "schema_version" => 1,
          "kind" => "temporary",
          "path" => workspace,
          "project_id" => nil
        })

      state = fold_live(state, session_id)

      assert state.workspace_view.workspace.kind == :temporary
      assert state.workspace_view.workspace.path == workspace

      {:ok, _} =
        Events.emit(session_id, "workspace.failed", %{"message" => "nope", "code" => "x"})

      state = fold_live(state, session_id)

      assert state.workspace_view.failure.payload["message"] == "nope"
      # The workspace identity survives a later failure record.
      assert state.workspace_view.workspace.path == workspace
    end
  end

  defp fold_live(state, session_id) do
    {state, _} =
      session_id
      |> Events.list_session()
      |> drop_folded(state)

    state
  end

  # Folds only the events not already folded into the state (by max_id).
  defp drop_folded(events, state) do
    SessionState.apply_events(state, Enum.filter(events, &(&1.id > (state.max_id || 0))))
  end

  defp emit!(session_id, type, payload) do
    {:ok, event} = Events.emit(session_id, type, payload)
    event
  end
end
