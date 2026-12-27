defmodule Stateagent.Events.ConsoleLoggerTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events
  alias Stateagent.Events.ConsoleLogger
  alias Stateagent.Events.Event

  @secret "CONSOLE_SECRET_NEVER_LOG"

  test "format/1 renders fixed identity and allowlisted diagnostics without raw payload" do
    event = %Event{
      session_id: "sess-fmt",
      type: "tool.result",
      event_id: "event-fmt",
      correlation_id: "corr-fmt",
      provenance: %{
        "schema_version" => 1,
        "actor" => %{"type" => "tool", "id" => "bash"},
        "initiated_by" => %{"type" => "agent", "id" => "session"}
      },
      payload: %{
        "code" => "tool_failed",
        "correlation_id" => "payload-corr",
        "command" => "echo #{@secret}",
        "headers" => [%{"Authorization" => "Bearer #{@secret}"}],
        "nested" => %{secret: @secret}
      },
      at: ~U[2026-08-24 12:34:56.789000Z]
    }

    line = ConsoleLogger.format(event)

    assert line =~ "tool.result"
    assert line =~ "sess-fmt"
    assert line =~ "12:34:56.789"
    assert line =~ "bash"
    assert line =~ "event_id=event-fmt"
    assert line =~ "correlation_id=corr-fmt"
    assert line =~ "code=tool_failed"
    assert line =~ "correlation_id=payload-corr"
    refute line =~ "command"
    refute line =~ "headers"
    refute line =~ @secret
    refute line =~ "\n"
  end

  test "format/1 leaves the raw event payload unchanged" do
    payload = %{"raw" => @secret, "code" => "Authorization: Bearer #{@secret}"}

    event = %Event{
      session_id: "sess-raw",
      type: "runner.raw",
      event_id: "event-raw",
      payload: payload,
      at: ~U[2026-08-24 12:34:56.789000Z]
    }

    line = ConsoleLogger.format(event)

    assert event.payload == payload
    assert event.payload["raw"] == @secret
    refute line =~ @secret
  end

  test "emission persists and broadcasts exact raw evidence while projection omits it" do
    session_id = "diagnostic-raw-#{System.unique_integer([:positive])}"
    payload = %{"raw" => @secret, "nested" => [%{"token" => @secret}]}
    :ok = Events.subscribe_session(session_id)

    assert {:ok, persisted} = Events.emit(session_id, "runner.raw", payload)
    assert_receive {:stateagent_event, broadcast}

    assert persisted.payload == payload
    assert broadcast.payload == payload
    assert hd(Events.list_session(session_id)).payload == payload
    refute ConsoleLogger.format(persisted) =~ @secret
  end
end
