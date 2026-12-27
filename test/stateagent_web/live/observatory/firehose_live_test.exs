defmodule StateagentWeb.Observatory.FirehoseLiveTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

  import Phoenix.LiveViewTest
  import Stateagent.EventsFixtures

  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Repo

  test "shows recent events from multiple sessions, linking to each", %{conn: conn} do
    a = seed_completed_session()
    b = seed_error_session()

    {:ok, view, html} = live(conn, ~p"/observatory/firehose")

    assert has_element?(view, "#firehose")
    assert html =~ a
    assert html =~ b
    assert has_element?(view, "#firehose a[href='/observatory/session/#{a}']")
    assert has_element?(view, "#firehose a[href='/observatory/session/#{b}']")
    assert has_element?(view, "#firehose .badge", "session.ended")
    assert has_element?(view, "#firehose .badge", "error")
  end

  test "tails new events live across sessions", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/observatory/firehose")
    assert html =~ "Waiting for events"

    a = seed_running_session()
    b = unique_session_id()
    {:ok, _} = Events.emit(b, "session.started", %{"prompt" => "second session"})

    assert has_element?(view, "#firehose a[href='/observatory/session/#{a}']")
    assert has_element?(view, "#firehose a[href='/observatory/session/#{b}']")
    assert has_element?(view, "#firehose .badge", "llm.request")
  end

  test "shows recorded actors and explicitly marks legacy events", %{conn: conn} do
    legacy_id = unique_session_id()
    {:ok, _} = Events.emit(legacy_id, "session.started", %{"prompt" => "legacy"})

    runner_id = unique_session_id()

    {:ok, _} =
      Events.emit(runner_id, "llm.request", %{"turn" => 1},
        provenance: Events.provenance(:runner, "claude", runner: Events.actor(:runner, "claude"))
      )

    {:ok, view, _html} = live(conn, ~p"/observatory/firehose")

    assert has_element?(view, "#firehose [id$='-actor']", "Claude Agent")
    assert has_element?(view, "#firehose [id$='-work']", "reasoning")

    assert has_element?(
             view,
             "#firehose [id$='-legacy']",
             "Legacy event · provenance unavailable"
           )
  end

  test "uses persisted ids for overlap and distinct same-timestamp DOM rows", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observatory/firehose")
    at = DateTime.utc_now()

    first = persisted_event(unique_session_id(), at, "first")
    second = persisted_event(unique_session_id(), at, "second")

    send(view.pid, {:stateagent_event, first})
    send(view.pid, {:stateagent_event, second})

    assert has_element?(view, "#fh-#{first.id}", "first")
    assert has_element?(view, "#fh-#{second.id}", "second")

    send(view.pid, {:stateagent_event, %{second | id: first.id, payload: %{"reason" => "stale"}}})
    refute render(view) =~ "stale"
  end

  defp persisted_event(session_id, at, reason) do
    Repo.insert!(
      Event.changeset(%Event{}, %{
        session_id: session_id,
        type: "error",
        payload: %{"reason" => reason},
        at: at,
        event_id: Ecto.UUID.generate()
      })
    )
  end
end
