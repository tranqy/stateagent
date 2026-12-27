defmodule Stateagent.Events.TokenBufferTest do
  use Stateagent.DataCase, async: false

  import Stateagent.EventsFixtures

  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions
  alias Stateagent.Events.TokenBuffer

  # The application tree runs the TokenBuffer singleton. Tests add to it
  # directly (emit_token's gating is covered by the synchronous fallback
  # every other test exercises, since batching is disabled in test.exs).
  # The flushes run in the buffer's process through this test's shared
  # sandbox owner; the interval stays far above test time so no timer
  # flush can escape it, and every test drains before it ends.
  setup do
    Application.put_env(:stateagent, :token_buffer_batch_size, 3)
    Application.put_env(:stateagent, :token_buffer_flush_interval_ms, 60_000)

    on_exit(fn ->
      Application.delete_env(:stateagent, :token_buffer_batch_size)
      Application.delete_env(:stateagent, :token_buffer_flush_interval_ms)
    end)

    :ok
  end

  defp deferred_token(session_id, delta) do
    # The shape emit_token hands to the buffer: broadcast already happened,
    # persisted id not yet assigned.
    %Event{
      id: nil,
      session_id: session_id,
      type: "llm.token",
      payload: %{"raw" => %{"delta" => delta}},
      at: DateTime.utc_now(),
      event_id: Ecto.UUID.generate()
    }
  end

  defp drain, do: assert(:ok = TokenBuffer.flush())

  test "defers token rows, then flushes them in emission order with their payloads" do
    session_id = unique_session_id()
    {:ok, _} = Events.emit(session_id, "session.started", %{"prompt" => "stream"})

    events =
      for n <- 1..4 do
        event = deferred_token(session_id, "#{n}")
        :ok = TokenBuffer.add(event)
        event
      end

    # Batch size 3 flushed the first three; the fourth waits for the drain.
    persisted = Events.list_session(session_id)
    assert Enum.count(persisted, &(&1.type == "llm.token")) == 3

    drain()

    persisted = Events.list_session(session_id)
    tokens = Enum.filter(persisted, &(&1.type == "llm.token"))

    assert Enum.map(tokens, & &1.payload["raw"]["delta"]) == ["1", "2", "3", "4"]
    # The broadcast identity is the persisted identity.
    assert Enum.map(tokens, & &1.event_id) == Enum.map(events, & &1.event_id)

    [summary] =
      Sessions.list_summaries() |> Enum.filter(&(&1.session_id == session_id))

    assert summary.event_count == 5
  end

  test "a supervisor shutdown flushes what is buffered" do
    session_id = unique_session_id()
    :ok = TokenBuffer.add(deferred_token(session_id, "last words"))

    :ok = Supervisor.terminate_child(Stateagent.Supervisor, TokenBuffer)
    {:ok, _pid} = Supervisor.restart_child(Stateagent.Supervisor, TokenBuffer)

    assert [%{type: "llm.token"}] = Events.list_session(session_id)
  end

  test "the spine stays complete when a synchronous emit races the batch" do
    session_id = unique_session_id()

    for n <- 1..7 do
      :ok = TokenBuffer.add(deferred_token(session_id, "#{n}"))
    end

    {:ok, _} = Events.emit(session_id, "session.ended", %{"stop_reason" => "closed"})

    drain()

    # Every event lands with its payload; a token still buffered when a
    # synchronous emit commits persists after it (per-type order is
    # preserved; the folds are insensitive to the token/structural
    # interleave).
    events = Events.list_session(session_id)
    assert length(events) == 8
    assert Enum.count(events, &(&1.type == "llm.token")) == 7
    assert Enum.any?(events, &(&1.type == "session.ended"))

    [summary] =
      Sessions.list_summaries() |> Enum.filter(&(&1.session_id == session_id))

    assert summary.event_count == 8
    assert summary.state == :ended
  end
end
