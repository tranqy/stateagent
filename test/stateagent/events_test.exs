defmodule Stateagent.EventsTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events
  alias Stateagent.Events.Event

  describe "emit/3" do
    test "fires the [:stateagent, :event, :emitted] telemetry event with a :type tag" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:stateagent, :event, :emitted]])

      {:ok, _event} = Events.emit("sess-telemetry", "llm.request", %{"model" => "test"})

      assert_receive {[:stateagent, :event, :emitted], ^ref, %{count: 1}, metadata}
      assert metadata.type == "llm.request"
      assert metadata.session_id == "sess-telemetry"
    end

    test "broadcasts on both the session topic and the firehose" do
      :ok = Events.subscribe_session("sess-pubsub")
      :ok = Events.subscribe_firehose()

      {:ok, _event} = Events.emit("sess-pubsub", "tool.call", %{"tool" => "bash"})

      assert_receive {:stateagent_event, %Event{session_id: "sess-pubsub", type: "tool.call"}}
      assert_receive {:stateagent_event, %Event{session_id: "sess-pubsub", type: "tool.call"}}
    end

    test "does not broadcast events for other sessions on a session topic" do
      :ok = Events.subscribe_session("sess-mine")

      {:ok, _event} = Events.emit("sess-other", "error", %{"reason" => "boom"})

      refute_receive {:stateagent_event, _}, 50
    end

    test "unsubscribe_session stops delivery and is idempotent" do
      :ok = Events.subscribe_session("sess-unsub")

      {:ok, _event} = Events.emit("sess-unsub", "turn.started", %{"turn" => 1})
      assert_receive {:stateagent_event, %Event{session_id: "sess-unsub"}}

      assert :ok = Events.unsubscribe_session("sess-unsub")
      assert :ok = Events.unsubscribe_session("sess-unsub")

      {:ok, _event} = Events.emit("sess-unsub", "turn.completed", %{"turn" => 1})
      refute_receive {:stateagent_event, _}, 50
    end

    test "persists the event with payload and timestamp" do
      payload = %{"raw" => %{"role" => "assistant", "content" => [%{"type" => "text"}]}}

      {:ok, event} = Events.emit("sess-persist", "llm.response", payload)

      assert event.id
      persisted = Repo.get!(Event, event.id)
      assert persisted.session_id == "sess-persist"
      assert persisted.type == "llm.response"
      assert persisted.payload == payload
      assert %DateTime{} = persisted.at
      assert persisted.event_id == event.event_id
      assert Ecto.UUID.cast(event.event_id) == {:ok, event.event_id}
    end

    test "broadcasts the same persisted row and causal identity that it returns" do
      :ok = Events.subscribe_session("sess-provenance")

      provenance =
        Events.provenance(:agent, "model",
          initiated_by: Events.actor(:user, "operator"),
          executor: Events.actor(:runner, "native"),
          runner: Events.actor(:runner, "native")
        )

      {:ok, persisted} =
        Events.emit("sess-provenance", "llm.response", %{"raw" => %{}},
          provenance: provenance,
          causation_id: "parent-id",
          correlation_id: "turn-id"
        )

      assert_receive {:stateagent_event, %Event{} = broadcast}
      assert broadcast == persisted
      assert broadcast.id
      assert Repo.get!(Event, broadcast.id) == broadcast
      assert broadcast.causation_id == "parent-id"
      assert broadcast.correlation_id == "turn-id"
      assert broadcast.provenance == provenance
      assert Repo.get!(Event, persisted.id).provenance == provenance
    end

    test "rejects a duplicate event_id without telemetry or PubSub side effects" do
      event_id = Ecto.UUID.generate()
      {:ok, _event} = Events.emit("sess-duplicate", "error", %{}, event_id: event_id)

      :ok = Events.subscribe_session("sess-duplicate")
      :ok = Events.subscribe_firehose()
      ref = :telemetry_test.attach_event_handlers(self(), [[:stateagent, :event, :emitted]])

      assert {:error, changeset} =
               Events.emit("sess-duplicate", "error", %{}, event_id: event_id)

      assert "has already been taken" in errors_on(changeset).event_id
      refute_receive {[:stateagent, :event, :emitted], ^ref, _, _}, 50
      refute_receive {:stateagent_event, _}, 10
      assert length(Events.list_session("sess-duplicate")) == 1
    end

    test "requires event_id for newly built events while reading legacy null rows" do
      changeset =
        Event.changeset(%Event{}, %{
          session_id: "sess-missing-id",
          type: "error",
          payload: %{},
          at: DateTime.utc_now()
        })

      assert "can't be blank" in errors_on(changeset).event_id

      legacy =
        Repo.insert!(%Event{
          session_id: "sess-legacy-null-id",
          type: "error",
          payload: %{},
          at: DateTime.utc_now()
        })

      assert [%Event{id: id, event_id: nil}] = Events.list_session("sess-legacy-null-id")
      assert id == legacy.id
    end

    test "legacy provenance remains null in storage and surfaces explicitly" do
      {:ok, event} = Events.emit("sess-legacy", "error", %{})
      assert event.provenance == nil

      assert Event.normalized_provenance(event) == %{
               "schema_version" => 1,
               "actor" => %{"type" => "unknown", "id" => "legacy"},
               "initiated_by" => %{"type" => "unknown", "id" => "legacy"},
               "legacy" => true
             }
    end

    test "rejects malformed provenance before broadcasting" do
      :ok = Events.subscribe_firehose()

      assert {:error, changeset} =
               Events.emit("sess-bad-provenance", "error", %{}, provenance: %{"actor" => %{}})

      assert "must be a valid version 1 provenance envelope" in errors_on(changeset).provenance
      refute_receive {:stateagent_event, _}, 10
    end

    test "rejects malformed optional executor and runner actors" do
      base = Events.provenance(:agent, "model")

      for malformed <- [
            Map.put(base, "executor", %{"type" => "imaginary", "id" => "x"}),
            Map.put(base, "runner", %{"type" => "runner"})
          ] do
        assert {:error, changeset} =
                 Events.emit("sess-bad-optional", "error", %{}, provenance: malformed)

        assert "contains an invalid executor or runner actor" in errors_on(changeset).provenance
      end
    end

    test "accepts atom types and normalizes them to strings" do
      {:ok, event} = Events.emit("sess-atom", :"session.started", %{})
      assert event.type == "session.started"
    end

    test "rejects unknown event types without side effects" do
      :ok = Events.subscribe_firehose()
      ref = :telemetry_test.attach_event_handlers(self(), [[:stateagent, :event, :emitted]])

      assert {:error, changeset} = Events.emit("sess-bad", "not.a.type", %{})
      assert "is invalid" in errors_on(changeset).type

      refute_receive {[:stateagent, :event, :emitted], ^ref, _, _}, 50
      refute_receive {:stateagent_event, _}, 10
      assert Events.list_session("sess-bad") == []
    end
  end

  describe "list_session/1" do
    test "returns a session's events in emission order" do
      types = ~w(session.started llm.request llm.token llm.response session.ended)

      for {type, i} <- Enum.with_index(types) do
        {:ok, _} = Events.emit("sess-order", type, %{"n" => i})
      end

      {:ok, _} = Events.emit("sess-unrelated", "error", %{})

      events = Events.list_session("sess-order")
      assert Enum.map(events, & &1.type) == types
      assert Enum.map(events, & &1.payload["n"]) == [0, 1, 2, 3, 4]
      assert Enum.all?(events, &(&1.session_id == "sess-order"))
    end

    test "returns an empty list for an unknown session" do
      assert Events.list_session("sess-nope") == []
    end
  end

  describe "list_session_range/2" do
    test "returns the (after_id, upto_id] window in ascending order" do
      events =
        for n <- 1..6 do
          {:ok, event} = Events.emit("sess-range", "error", %{"n" => n})
          event
        end

      range =
        Events.list_session_range("sess-range",
          after_id: Enum.at(events, 1).id,
          upto_id: Enum.at(events, 3).id
        )

      assert Enum.map(range, & &1.payload["n"]) == [3, 4]

      # Token rows can be excluded for the partial-index catch-up path.
      {:ok, _} = Events.emit("sess-range", "llm.token", %{"n" => 7})

      assert Enum.map(
               Events.list_session_range("sess-range",
                 after_id: Enum.at(events, 3).id,
                 upto_id: Enum.at(events, 3).id + 10,
                 exclude_tokens: true
               ),
               & &1.payload["n"]
             ) == [5, 6]
    end
  end

  describe "latest_event_id/1" do
    test "reads the newest event's stable id without loading the log" do
      {:ok, _} = Events.emit("sess-latest", "session.started", %{})
      {:ok, last} = Events.emit("sess-latest", "session.ended", %{})

      assert Events.latest_event_id("sess-latest") == last.event_id
      assert Events.latest_event_id("sess-latest-nope") == nil
    end
  end

  describe "page_session/2" do
    test "uses an exclusive persisted-id cursor with stable bounded pages" do
      events =
        for n <- 1..7 do
          {:ok, event} = Events.emit("sess-page", "error", %{"n" => n})
          event
        end

      first = Events.page_session("sess-page", limit: 3)
      assert Enum.map(first.events, & &1.payload["n"]) == [5, 6, 7]
      assert first.has_more?
      assert first.next_cursor == Enum.at(events, 4).id

      second = Events.page_session("sess-page", limit: 3, before_id: first.next_cursor)
      assert Enum.map(second.events, & &1.payload["n"]) == [2, 3, 4]
      assert second.has_more?
      assert second.next_cursor == Enum.at(events, 1).id

      third = Events.page_session("sess-page", limit: 3, before_id: second.next_cursor)
      assert Enum.map(third.events, & &1.payload["n"]) == [1]
      refute third.has_more?
      assert third.next_cursor == hd(events).id
    end

    test "filters tokens before the limit and isolates sessions" do
      {:ok, first} = Events.emit("sess-filtered-page", "session.started", %{})

      for n <- 1..5 do
        {:ok, _} = Events.emit("sess-filtered-page", "llm.token", %{"n" => n})
      end

      {:ok, last} = Events.emit("sess-filtered-page", "session.ended", %{})
      {:ok, _} = Events.emit("sess-other-page", "error", %{})

      page = Events.page_session("sess-filtered-page", limit: 2, include_tokens: false)

      assert Enum.map(page.events, & &1.id) == [first.id, last.id]
      refute page.has_more?
      assert Enum.all?(page.events, &(&1.session_id == "sess-filtered-page"))
      assert length(Events.list_session("sess-filtered-page")) == 7
    end
  end

  describe "Event.types/0" do
    test "covers the full taxonomy" do
      assert Event.types() == ~w(
               session.started
               session.ended
               workspace.resolved
               workspace.failed
               selection.requested
               selection.capabilities
               selection.validated
               selection.resolved
               selection.confirmation
               selection.rejected
               context.strategy.selected
               context.strategy.rejected
               context.integration.started
               context.integration.request
               context.integration.response
               context.integration.completed
               context.integration.failed
               context.integration.judge
               delegation.preference
               delegation.requested
               delegation.candidate_evaluated
               delegation.selected
               delegation.user_decided
               delegation.acknowledgement_required
               delegation.launched
               delegation.progressed
               delegation.continued
               delegation.cancelled
               delegation.failed
               delegation.completed
               turn.started
               turn.paused
               turn.extended
               turn.completed
               message.user
               llm.request
               llm.retry
               llm.response
               llm.token
               tool.call
               tool.result
               runner.raw
               os.spawned
               os.reaped
               permission.check
               browser.host.connected
               browser.host.disconnected
               browser.host.rejected
               browser.attachment.changed
               browser.request.started
               browser.request.completed
               browser.request.failed
               browser.artifact.stored
               browser.wire
               auth.check
               error
             )
    end
  end

  test "emit_batch persists all rows before publishing them" do
    session_id = "sess-atomic-batch"
    :ok = Events.subscribe_session(session_id)

    assert {:ok, [first, second]} =
             Events.emit_batch([
               {session_id, "browser.request.started", %{"n" => 1}, []},
               {session_id, "browser.request.completed", %{"n" => 2}, [causation_id: "cause-1"]}
             ])

    assert_receive {:stateagent_event, ^first}
    assert length(Events.list_session(session_id)) == 2
    assert_receive {:stateagent_event, ^second}
  end

  test "emit_batch failure persists and publishes nothing" do
    session_id = "sess-failed-atomic-batch"
    :ok = Events.subscribe_session(session_id)

    assert {:error, _changeset} =
             Events.emit_batch([
               {session_id, "browser.request.started", %{}, []},
               {session_id, "not.a.type", %{}, []}
             ])

    assert Events.list_session(session_id) == []
    refute_receive {:stateagent_event, _}
  end

  test "emit_batch duplicate event ids do not republish committed rows" do
    session_id = "sess-idempotent-batch"
    event_id = Ecto.UUID.generate()
    :ok = Events.subscribe_session(session_id)
    batch = [{session_id, "browser.request.completed", %{}, [event_id: event_id]}]

    assert {:ok, [_event]} = Events.emit_batch(batch)
    assert_receive {:stateagent_event, _event}

    assert {:error, _changeset} = Events.emit_batch(batch)
    refute_receive {:stateagent_event, _event}
    assert length(Events.list_session(session_id)) == 1
  end
end
