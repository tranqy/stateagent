defmodule Stateagent.Browser.IntegrationMalformedRedactionTest do
  use Stateagent.DataCase, async: false
  import Phoenix.ChannelTest

  alias Stateagent.Browser.Broker
  alias Stateagent.Events
  alias Stateagent.Events.Event

  @endpoint StateagentWeb.Endpoint

  setup do
    {:ok, pairing} = Broker.issue_pairing()

    {:ok, socket} = connect(StateagentWeb.BrowserSocket, %{})

    {:ok, reply, socket} =
      subscribe_and_join(socket, "browser:host", %{
        "auth" => %{"pairing_code" => pairing.pairing_code},
        "hello" => fixture!("hello")
      })

    %{
      socket: socket,
      host_id: reply["host_id"],
      credential: reply["credential"],
      generation: reply["welcome"]["connection_generation"]
    }
  end

  test "malformed envelopes pushed as handle_in reply with structured protocol errors and emit nothing",
       %{
         socket: socket,
         host_id: host_id,
         generation: generation
       } do
    sent_at = DateTime.utc_now() |> DateTime.to_iso8601()

    base = %{
      "protocol_version" => 1,
      "kind" => "response",
      "message_id" => "message-malformed-base",
      "sent_at" => sent_at,
      "connection_generation" => generation,
      "sequence" => 1,
      "body" => %{
        "request_id" => "request-malformed-base",
        "operation" => "browser_status",
        "result" => %{"connection_status" => "connected", "attached" => false}
      }
    }

    request =
      %{
        base
        | "kind" => "request",
          "message_id" => "message-malformed-request",
          "sequence" => 2,
          "body" => %{
            "request_id" => "request-malformed-request",
            "operation" => "browser_status",
            "deadline_ms" => 9_467_846_400_000,
            "params" => %{}
          }
      }

    deep = Enum.reduce(1..18, %{}, fn index, acc -> %{Integer.to_string(index) => acc} end)

    malformed = [
      {"missing protocol_version", Map.delete(base, "protocol_version")},
      {"bad protocol_version", %{base | "protocol_version" => 2}},
      {"unknown kind", %{base | "kind" => "command"}},
      {"unknown operation in request",
       %{request | "body" => %{request["body"] | "operation" => "evaluate"}}},
      {"oversized body",
       put_in(base, ["body", "result", "padding"], String.duplicate("x", 270_000))},
      {"over-deep nesting", Map.put(base, "payload", deep)},
      {"api_key in request params",
       put_in(request, ["body", "params", "api_key"], "WIRE-SECRET-SENTINEL")},
      {"pairing_code at top level", Map.put(base, "pairing_code", "WIRE-SECRET-SENTINEL")},
      {"password nested in body",
       put_in(base, ["body", "result", "password"], "WIRE-SECRET-SENTINEL")},
      {"empty message_id", %{base | "message_id" => ""}},
      {"overlong message_id", %{base | "message_id" => String.duplicate("x", 200)}},
      {"newline in message_id", %{base | "message_id" => "message\nmalformed"}},
      {"bad sent_at", %{base | "sent_at" => "not-a-timestamp"}},
      {"missing sent_at", Map.delete(base, "sent_at")}
    ]

    for {_label, envelope} <- malformed do
      ref = push(socket, "envelope", envelope)

      assert_reply ref, :error, %{
        "code" => "malformed_message",
        "message" => "Browser host message is malformed"
      }
    end

    ref = push(socket, "envelope", "garbage-string")
    assert_reply ref, :error, %{"code" => "malformed_message"}

    ref = push(socket, "envelope", request)
    assert_reply ref, :error, %{"code" => "malformed_message"}

    assert length(Events.list_session("browser-host:#{host_id}")) == 1

    # Refused envelopes still use up their sequence, as the host counted them.
    unknown = %{base | "sequence" => 3, "message_id" => "message-unknown-request"}
    ref = push(socket, "envelope", unknown)
    assert_reply ref, :error, %{"code" => "stale", "message" => "Browser target state is stale"}

    assert :ok = Broker.disconnect(host_id, generation)
    _ = :sys.get_state(Broker)
  end

  test "request replay, canonical hash conflicts, and inbound sequence fencing through the real channel",
       %{
         socket: socket,
         host_id: host_id,
         generation: generation
       } do
    session = "session-sequence"
    deadline = System.system_time(:millisecond) + 5_000
    parent = self()
    result = %{"connection_status" => "connected", "attached" => false}

    request_task(parent, fn ->
      Broker.request(Broker, session, host_id, "browser_status", %{},
        request_id: "status-1",
        deadline_ms: deadline
      )
    end)

    assert_push "envelope",
                %{"kind" => "request", "body" => %{"request_id" => "status-1"}} =
                  request_env

    ref =
      push(
        socket,
        "envelope",
        response(generation, 1, "response-status-1", request_env["body"], result)
      )

    assert_reply ref, :ok
    assert_receive {:request_result, {:ok, ^result}}

    _ = :sys.get_state(Broker)
    assert length(Events.list_session(session)) == 5

    assert {:ok, ^result} =
             Broker.request(Broker, session, host_id, "browser_status", %{},
               request_id: "status-1",
               deadline_ms: deadline
             )

    refute_push "envelope", _

    assert {:error, %{"code" => "duplicate_conflict"}} =
             Broker.request(Broker, session, host_id, "browser_status", %{},
               request_id: "status-1",
               deadline_ms: deadline + 1
             )

    assert length(Events.list_session(session)) == 5

    ref =
      push(
        socket,
        "envelope",
        response(generation, 1, "response-status-1", request_env["body"], result)
      )

    assert_reply ref, :ok
    assert length(Events.list_session(session)) == 5

    ref =
      push(socket, "envelope", %{
        response(generation, 1, "response-status-1", request_env["body"], result)
        | "message_id" => "response-status-1-conflict"
      })

    assert_reply ref, :error, %{"code" => "duplicate_conflict"}

    request_task(parent, fn ->
      Broker.request(Broker, session, host_id, "browser_status", %{},
        request_id: "status-2",
        deadline_ms: deadline
      )
    end)

    assert_push "envelope",
                %{"kind" => "request", "body" => %{"request_id" => "status-2"}} =
                  second_env

    ref =
      push(
        socket,
        "envelope",
        response(generation, 2, "response-status-2", second_env["body"], result)
      )

    assert_reply ref, :ok
    assert_receive {:request_result, {:ok, ^result}}

    ancient = %{
      "protocol_version" => 1,
      "kind" => "response",
      "message_id" => "response-ancient",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => 1,
      "body" => %{"request_id" => "status-1", "operation" => "browser_status", "result" => result}
    }

    ref = push(socket, "envelope", ancient)
    assert_reply ref, :error, %{"code" => "stale"}

    ref =
      push(
        socket,
        "envelope",
        %{ancient | "sequence" => 4, "message_id" => "response-gapped"}
      )

    assert_reply ref, :error, %{"code" => "malformed_message"}

    assert :ok = Broker.disconnect(host_id, generation)
    _ = :sys.get_state(Broker)
  end

  test "reconnect fences the prior generation and stale generation envelopes are rejected", %{
    socket: _first_socket,
    host_id: host_id,
    credential: credential,
    generation: first_generation
  } do
    {:ok, socket} = connect(StateagentWeb.BrowserSocket, %{})

    {:ok, reply, socket} =
      subscribe_and_join(socket, "browser:host", %{
        "auth" => %{"host_id" => host_id, "credential" => credential},
        "hello" => fixture!("hello")
      })

    generation = reply["welcome"]["connection_generation"]
    assert generation != first_generation

    assert_push "fenced", %{"connection_generation" => ^first_generation}

    stale_response = %{
      "protocol_version" => 1,
      "kind" => "response",
      "message_id" => "message-stale-generation",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => first_generation,
      "sequence" => 1,
      "body" => %{
        "request_id" => "request-stale-generation",
        "operation" => "browser_status",
        "result" => %{"connection_status" => "connected", "attached" => false}
      }
    }

    ref = push(socket, "envelope", stale_response)
    assert_reply ref, :error, %{"code" => "stale", "message" => "Browser target state is stale"}

    parent = self()

    request_task(parent, fn ->
      Broker.request(
        Broker,
        "session-post-reconnect",
        host_id,
        "browser_status",
        %{},
        request_id: "post-reconnect-status",
        deadline_ms: System.system_time(:millisecond) + 5_000
      )
    end)

    assert_push "envelope",
                %{"kind" => "request", "body" => %{"request_id" => "post-reconnect-status"}} =
                  request_env

    result = %{"connection_status" => "connected", "attached" => false}

    ref =
      push(
        socket,
        "envelope",
        response(generation, 1, "response-post-reconnect", request_env["body"], result)
      )

    assert_reply ref, :ok
    assert_receive {:request_result, {:ok, ^result}}

    assert :ok = Broker.disconnect(host_id, generation)
    _ = :sys.get_state(Broker)
  end

  test "browser events sanitize wire evidence and never leak raw secrets", %{
    socket: socket,
    host_id: host_id,
    generation: generation,
    credential: credential
  } do
    session = "session-redaction"
    :ok = Events.subscribe_session(session)

    userinfo_sentinel = "USERINFO-CREDENTIAL-SENTINEL"
    query_sentinel = "QUERY-CREDENTIAL-SENTINEL"
    fragment_sentinel = "FRAGMENT-CREDENTIAL-SENTINEL"
    nav_query_sentinel = "NAV-QUERY-CREDENTIAL-SENTINEL"
    nav_key_sentinel = "NAV-KEY-CREDENTIAL-SENTINEL"
    nav_fragment_sentinel = "NAV-FRAGMENT-CREDENTIAL-SENTINEL"
    result_sentinel = "RESULT-CREDENTIAL-SENTINEL"
    response_sentinel = "RESPONSE-CREDENTIAL-SENTINEL"

    poisoned_proposal_url =
      "https://user:#{userinfo_sentinel}@example.com/login?token=#{query_sentinel}##{fragment_sentinel}"

    proposal = %{
      "protocol_version" => 1,
      "kind" => "host_event",
      "message_id" => "message-proposal-redaction",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => 1,
      "body" => %{
        "data" => %{
          "event" => "attach_proposed",
          "attach_proposal_id" => "proposal-redaction-1",
          "url" => poisoned_proposal_url,
          "title" => "Example"
        }
      }
    }

    ref = push(socket, "envelope", proposal)
    assert_reply ref, :ok

    host_events = Events.list_session("browser-host:#{host_id}")
    assert Enum.any?(host_events, &(&1.type == "browser.host.connected"))
    changed = Enum.find(host_events, &(&1.type == "browser.attachment.changed"))
    assert changed.payload["target"]["url"] == "https://example.com/login?token=%5BREDACTED%5D"

    host_evidence = inspect(host_events)

    for sentinel <- [userinfo_sentinel, query_sentinel, fragment_sentinel, credential] do
      refute host_evidence =~ sentinel
    end

    deadline = System.system_time(:millisecond) + 5_000
    parent = self()

    request_task(parent, fn ->
      Broker.request(
        Broker,
        session,
        host_id,
        "browser_attach",
        %{"user_gesture" => true, "attach_proposal_id" => "proposal-redaction-1"},
        request_id: "attach-redaction-1",
        deadline_ms: deadline
      )
    end)

    assert_push "envelope",
                %{"kind" => "request", "body" => %{"request_id" => "attach-redaction-1"}} =
                  attach_request

    attach_result = %{
      "attachment_id" => "attachment-redaction-1",
      "document_id" => "document-redaction-1",
      "attach_proposal_id" => "proposal-redaction-1",
      "url" => "https://example.com/landing?password=#{result_sentinel}",
      "title" => "Example"
    }

    ref =
      push(
        socket,
        "envelope",
        response(
          generation,
          2,
          "response-attach-redaction",
          attach_request["body"],
          attach_result
        )
      )

    assert_reply ref, :ok
    assert_receive {:request_result, {:ok, %{"attachment_id" => "attachment-redaction-1"}}}

    permission = next_event()
    assert permission.type == "permission.check"
    assert permission.correlation_id == "attach-redaction-1"

    started = next_event()
    assert started.type == "browser.request.started"
    assert started.causation_id == permission.event_id
    assert started.correlation_id == "attach-redaction-1"

    attach_wire_out = next_event()
    assert attach_wire_out.type == "browser.wire"
    assert attach_wire_out.causation_id == started.event_id
    assert attach_wire_out.correlation_id == "attach-redaction-1"

    attach_wire_in = next_event()
    assert attach_wire_in.type == "browser.wire"
    assert attach_wire_in.causation_id == started.event_id

    completed = next_event()
    assert completed.type == "browser.request.completed"
    assert completed.causation_id == started.event_id

    attached = next_event()
    assert attached.type == "browser.attachment.changed"
    assert attached.payload["state"] == "attached"

    nav_url =
      "https://example.com/secure?token=#{nav_query_sentinel}&api_key=#{nav_key_sentinel}##{nav_fragment_sentinel}"

    request_task(parent, fn ->
      Broker.request(
        Broker,
        session,
        host_id,
        "browser_navigate",
        %{
          "attachment_id" => "attachment-redaction-1",
          "document_id" => "document-redaction-1",
          "url" => nav_url
        },
        request_id: "navigate-redaction-1",
        deadline_ms: deadline
      )
    end)

    assert_push "envelope",
                %{"kind" => "request", "body" => %{"request_id" => "navigate-redaction-1"}} =
                  nav_request

    assert nav_request["body"]["params"]["url"] == nav_url

    nav_result = %{
      "attachment_id" => "attachment-redaction-1",
      "document_id" => "document-redaction-2",
      "url" => "https://example.com/secure?token=#{response_sentinel}"
    }

    ref =
      push(
        socket,
        "envelope",
        response(generation, 3, "response-navigate-redaction", nav_request["body"], nav_result)
      )

    assert_reply ref, :ok
    assert_receive {:request_result, {:ok, %{"document_id" => "document-redaction-2"}}}

    nav_permission = next_event()
    assert nav_permission.type == "permission.check"
    assert nav_permission.correlation_id == "navigate-redaction-1"

    nav_started = next_event()
    assert nav_started.type == "browser.request.started"
    assert nav_started.causation_id == nav_permission.event_id

    nav_wire_out = next_event()
    assert nav_wire_out.type == "browser.wire"
    assert nav_wire_out.causation_id == nav_started.event_id

    nav_wire_in = next_event()
    assert nav_wire_in.type == "browser.wire"

    nav_completed = next_event()
    assert nav_completed.type == "browser.request.completed"

    _ = :sys.get_state(Broker)

    events = Events.list_session(session)
    assert Enum.count(events, &(&1.type == "browser.wire")) == 4

    wires = Enum.filter(events, &(&1.type == "browser.wire"))

    attach_wire_out =
      Enum.find(
        wires,
        &(&1.payload["direction"] == "outbound" and
            &1.payload["value"]["body"]["request_id"] == "attach-redaction-1")
      )

    assert attach_wire_out.payload["value"]["body"]["params"]["attach_proposal_id"] ==
             "proposal-redaction-1"

    attach_wire_in =
      Enum.find(
        wires,
        &(&1.payload["direction"] == "inbound" and
            &1.payload["value"]["body"]["request_id"] == "attach-redaction-1")
      )

    assert attach_wire_in.payload["metadata"]["redacted"]

    assert attach_wire_in.payload["value"]["body"]["result"]["url"] ==
             "https://example.com/landing?password=%5BREDACTED%5D"

    attach_completed =
      Enum.find(
        events,
        &(&1.type == "browser.request.completed" and &1.correlation_id == "attach-redaction-1")
      )

    assert attach_completed.payload["result"]["url"] ==
             "https://example.com/landing?password=%5BREDACTED%5D"

    nav_permission =
      Enum.find(
        events,
        &(&1.type == "permission.check" and &1.correlation_id == "navigate-redaction-1")
      )

    assert nav_permission.payload["decision"] == "allowed"

    assert nav_permission.payload["destination"] ==
             "https://example.com/secure?token=%5BREDACTED%5D&api_key=%5BREDACTED%5D"

    assert nav_permission.payload["origin"] == "https://example.com"

    nav_started =
      Enum.find(
        events,
        &(&1.type == "browser.request.started" and &1.correlation_id == "navigate-redaction-1")
      )

    refute Map.has_key?(nav_started.payload, "params")

    nav_wire_out =
      Enum.find(
        wires,
        &(&1.payload["direction"] == "outbound" and
            &1.payload["value"]["body"]["request_id"] == "navigate-redaction-1")
      )

    assert nav_wire_out.payload["value"]["protocol_version"] == 1

    assert nav_wire_out.payload["value"]["body"]["params"]["url"] ==
             "https://example.com/secure?token=%5BREDACTED%5D&api_key=%5BREDACTED%5D"

    nav_metadata = nav_wire_out.payload["metadata"]
    assert nav_metadata["redacted"]
    assert nav_metadata["redacted_fields"] >= 1
    assert nav_metadata["original_bytes"] > nav_metadata["retained_bytes"]
    assert is_binary(nav_metadata["sha256"])

    nav_wire_in =
      Enum.find(
        wires,
        &(&1.payload["direction"] == "inbound" and
            &1.payload["value"]["body"]["request_id"] == "navigate-redaction-1")
      )

    assert nav_wire_in.payload["value"]["body"]["result"]["url"] ==
             "https://example.com/secure?token=%5BREDACTED%5D"

    nav_completed =
      Enum.find(
        events,
        &(&1.type == "browser.request.completed" and &1.correlation_id == "navigate-redaction-1")
      )

    assert nav_completed.payload["result"]["url"] ==
             "https://example.com/secure?token=%5BREDACTED%5D"

    persisted = inspect(events)
    host_persisted = inspect(Events.list_session("browser-host:#{host_id}"))

    for sentinel <- [
          userinfo_sentinel,
          query_sentinel,
          fragment_sentinel,
          nav_query_sentinel,
          nav_key_sentinel,
          nav_fragment_sentinel,
          result_sentinel,
          response_sentinel,
          credential
        ] do
      refute persisted =~ sentinel
      refute host_persisted =~ sentinel
    end

    assert persisted =~ "%5BREDACTED%5D"

    assert :ok = Broker.disconnect(host_id, generation)
  end

  defp next_event do
    assert_receive {:stateagent_event, %Event{} = event}
    event
  end

  defp request_task(parent, function) do
    start_supervised!(
      Task.child_spec(fn -> send(parent, {:request_result, function.()}) end)
      |> Map.put(:id, {:request, System.unique_integer([:positive])})
    )
  end

  defp response(generation, sequence, message_id, request_body, result) do
    %{
      "protocol_version" => 1,
      "kind" => "response",
      "message_id" => message_id,
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => sequence,
      "body" => %{
        "request_id" => request_body["request_id"],
        "operation" => request_body["operation"],
        "result" => result
      }
    }
  end

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
