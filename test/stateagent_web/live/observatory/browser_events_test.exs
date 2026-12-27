defmodule StateagentWeb.Observatory.BrowserEventsTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

  import Phoenix.LiveViewTest
  import Stateagent.EventsFixtures

  alias Stateagent.Events

  @provenance Events.provenance(:harness, "browser-broker")

  test "firehose renders browser host and request events with badges and work labels", %{
    conn: conn
  } do
    session_id = unique_session_id()

    {:ok, connected} =
      Events.emit(
        session_id,
        "browser.host.connected",
        %{"host" => "chrome", "extension_version" => "1.4.2"},
        provenance: @provenance
      )

    {:ok, completed} =
      Events.emit(
        session_id,
        "browser.request.completed",
        %{"request_id" => "req-1", "url" => "https://example.com", "status" => 200},
        provenance: @provenance
      )

    {:ok, view, _html} = live(conn, ~p"/observatory/firehose")

    assert has_element?(view, "#firehose")
    assert has_element?(view, "#fh-#{connected.id}")
    assert has_element?(view, "#fh-#{completed.id}")

    assert has_element?(view, "#firehose .badge", "browser.host.connected")
    assert has_element?(view, "#firehose .badge", "browser.request.completed")

    assert has_element?(view, "#fh-#{connected.id}-work", "host connected")
    assert has_element?(view, "#fh-#{completed.id}-work", "request completed")

    assert has_element?(
             view,
             "#firehose a[href='/observatory/session/#{session_id}']"
           )
  end

  test "firehose bounds oversized browser.wire payloads in the row summary", %{conn: conn} do
    session_id = unique_session_id()

    {:ok, wire} =
      Events.emit(
        session_id,
        "browser.wire",
        %{
          "direction" => "outbound",
          "request_id" => "req-1",
          "line" => String.duplicate("x", 400)
        },
        provenance: @provenance
      )

    {:ok, view, _html} = live(conn, ~p"/observatory/firehose")

    assert has_element?(view, "#fh-#{wire.id}")
    assert has_element?(view, "#fh-#{wire.id}-work", "wire evidence")
    assert has_element?(view, "#firehose .badge", "browser.wire")
  end

  test "session view renders a stored browser artifact with badge and work label", %{
    conn: conn
  } do
    session_id = unique_session_id()

    {:ok, _} =
      Events.emit(
        session_id,
        "browser.host.connected",
        %{"host" => "chrome", "extension_version" => "1.4.2"},
        provenance: @provenance
      )

    {:ok, artifact} =
      Events.emit(
        session_id,
        "browser.artifact.stored",
        %{
          "artifact_id" => "art-1",
          "kind" => "screenshot",
          "path" => "artifacts/req-1/screenshot.png"
        },
        provenance: @provenance
      )

    {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
    view |> element("#tab-raw") |> render_click()

    assert has_element?(view, "#raw-feed")
    assert has_element?(view, "#raw-#{artifact.event_id}")
    assert has_element?(view, "#raw-feed .badge", "browser.artifact.stored")
    assert has_element?(view, "#raw-provenance-#{artifact.event_id}", "browser artifact stored")
    assert has_element?(view, "#actor-raw-#{artifact.event_id}", "State Agent Harness")
  end
end
