defmodule Stateagent.Browser.BrokerTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Browser.Broker
  alias Stateagent.Events

  setup do
    name = Module.concat(__MODULE__, "Broker#{System.unique_integer([:positive])}")
    broker = start_supervised!({Broker, name: name})
    %{broker: broker, hello: fixture!("hello")}
  end

  test "single-use pairing issues a reconnectable credential and fences the prior generation", %{
    broker: broker,
    hello: hello
  } do
    {:ok, pairing} = Broker.issue_pairing(broker)

    assert {:ok, first} =
             Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    assert {:error, :unauthorized} =
             Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    parent = self()

    replacement =
      start_supervised!(
        Task.child_spec(fn -> forward(parent) end)
        |> Map.put(:id, {:replacement, System.unique_integer([:positive])})
      )

    assert {:ok, second} =
             Broker.connect(
               broker,
               %{"host_id" => first.host_id, "credential" => first.credential},
               replacement,
               hello
             )

    first_generation = first.generation
    assert_receive {:browser_fenced, ^first_generation}
    assert second.generation != first.generation
    assert second.capabilities == first.capabilities
  end

  test "event persistence failure prevents connection state from becoming observable", %{
    broker: broker,
    hello: hello
  } do
    previous = Application.get_env(:stateagent, :browser_event_emitter)

    Application.put_env(:stateagent, :browser_event_emitter, fn _sid, _type, _payload, _opts ->
      {:error, :injected}
    end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:stateagent, :browser_event_emitter, previous),
        else: Application.delete_env(:stateagent, :browser_event_emitter)
    end)

    {:ok, pairing} = Broker.issue_pairing(broker)

    assert {:error, :unavailable} =
             Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    assert {:error, %{"code" => "unavailable"}} = Broker.status(broker, "unknown-host")
  end

  test "attach request is leased, correlated and completed by the current generation", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    session_id = "session-browser-attach"
    :ok = Events.subscribe_session(session_id)

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               proposal(connection.generation, 1)
             )

    assert {:ok, %{attachment: nil}} = Broker.status(broker, connection.host_id)
    parent = self()
    deadline = System.system_time(:millisecond) + 5_000

    attach_params = %{
      "user_gesture" => true,
      "attach_proposal_id" => "proposal-opaque-1"
    }

    _caller =
      start_supervised!(
        {Task,
         fn ->
           result =
             Broker.request(
               broker,
               session_id,
               connection.host_id,
               "browser_attach",
               attach_params,
               request_id: "request-attach-1",
               deadline_ms: deadline
             )

           send(parent, {:request_result, result})
         end}
      )

    assert_receive {:browser_request, request}
    assert request["body"]["request_id"] == "request-attach-1"

    response =
      response(connection.generation, 2, "response-attach-1", request["body"], %{
        "attachment_id" => "attachment-opaque-1",
        "document_id" => "document-opaque-1",
        "attach_proposal_id" => "proposal-opaque-1",
        "url" => "https://example.com/",
        "title" => "Example"
      })

    assert :ok = Broker.receive_envelope(broker, connection.host_id, response)
    assert_receive {:request_result, {:ok, %{"attachment_id" => "attachment-opaque-1"}}}

    assert {:ok, status} = Broker.status(broker, connection.host_id, session_id)
    assert status.attachment.session_id == session_id

    assert {:ok, redacted} = Broker.status(broker, connection.host_id, "different-session")
    assert redacted.attached
    assert redacted.attachment == :owned_by_other_session
    refute inspect(redacted) =~ session_id

    assert {:ok, %{"attachment_id" => "attachment-opaque-1"}} =
             Broker.request(
               broker,
               session_id,
               connection.host_id,
               "browser_attach",
               attach_params,
               request_id: "request-attach-1",
               deadline_ms: deadline
             )

    refute_receive {:browser_request, _}

    assert {:error, %{"code" => "duplicate_conflict"}} =
             Broker.request(
               broker,
               session_id,
               connection.host_id,
               "browser_attach",
               %{attach_params | "attach_proposal_id" => "different-proposal"},
               request_id: "request-attach-1",
               deadline_ms: deadline
             )

    assert Enum.any?(Events.list_session(session_id), &(&1.type == "browser.request.completed"))
    refute inspect(Events.list_session(session_id)) =~ connection.credential
  end

  test "stale generations and malformed messages cannot complete a request", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)

    stale = %{
      "protocol_version" => 1,
      "kind" => "response",
      "message_id" => "response-stale-1",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => "generation-stale",
      "sequence" => 1,
      "body" => %{
        "request_id" => "request-missing",
        "operation" => "browser_status",
        "result" => %{"connection_status" => "connected", "attached" => false}
      }
    }

    assert {:error, %{"code" => "stale"}} =
             Broker.receive_envelope(broker, connection.host_id, stale)

    assert {:error, %{"code" => "malformed_message"}} =
             Broker.receive_envelope(broker, connection.host_id, %{"credential" => "secret"})
  end

  test "expired deadlines fail without dispatch", %{broker: broker, hello: hello} do
    connection = paired_connection(broker, hello)

    assert {:error, %{"code" => "invalid_deadline"}} =
             Broker.request(
               broker,
               "session-timeout",
               connection.host_id,
               "browser_status",
               %{},
               deadline_ms: System.system_time(:millisecond) - 1
             )

    refute_receive {:browser_request, _}
  end

  test "permission decisions are persisted causally before dispatch and denial is observable", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    parent = self()
    session_id = "session-permission-order"

    _caller =
      request_task(parent, fn ->
        Broker.request(
          broker,
          session_id,
          connection.host_id,
          "browser_status",
          %{},
          request_id: "permission-status"
        )
      end)

    assert_receive {:browser_request, _request}
    [permission, started, wire] = Events.list_session(session_id)
    assert permission.type == "permission.check"
    assert permission.payload["decision"] == "allowed"
    assert started.causation_id == permission.event_id
    assert wire.causation_id == started.event_id
    assert permission.correlation_id == "permission-status"

    assert {:error, %{"code" => "restricted"}} =
             Broker.request(
               broker,
               "session-permission-denied",
               connection.host_id,
               "browser_snapshot",
               %{"attachment_id" => "missing", "document_id" => "missing"}
             )

    refute_receive {:browser_request, _}
    [denied] = Events.list_session("session-permission-denied")
    assert denied.type == "permission.check"
    assert denied.payload["decision"] == "denied"

    assert :ok = Broker.disconnect(broker, connection.host_id, connection.generation)
    assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
  end

  test "terminal timeout is replayed without redispatch and conflicting reuse is rejected", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    parent = self()
    deadline = System.system_time(:millisecond) + 100

    _caller =
      request_task(parent, fn ->
        Broker.request(
          broker,
          "session-terminal-timeout",
          connection.host_id,
          "browser_status",
          %{},
          request_id: "request-terminal-timeout",
          deadline_ms: deadline
        )
      end)

    assert_receive {:browser_request, _request}
    assert_receive {:request_result, {:error, %{"code" => "timed_out"}}}, 1_000

    assert {:error, %{"code" => "timed_out"}} =
             Broker.request(
               broker,
               "session-terminal-timeout",
               connection.host_id,
               "browser_status",
               %{},
               request_id: "request-terminal-timeout",
               deadline_ms: deadline
             )

    refute_receive {:browser_request, _}

    assert {:error, %{"code" => "duplicate_conflict"}} =
             Broker.request(
               broker,
               "session-terminal-timeout",
               connection.host_id,
               "browser_status",
               %{"changed" => true},
               request_id: "request-terminal-timeout",
               deadline_ms: deadline
             )
  end

  test "disconnect resolves an in-flight request as outcome unknown", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    parent = self()

    _caller =
      start_supervised!(
        {Task,
         fn ->
           result =
             Broker.request(
               broker,
               "session-disconnect",
               connection.host_id,
               "browser_status",
               %{}
             )

           send(parent, {:request_result, result})
         end}
      )

    assert_receive {:browser_request, _request}
    assert :ok = Broker.disconnect(broker, connection.host_id, connection.generation)
    assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
  end

  test "proposal replay is idempotent and replacement makes the old identity stale", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    first = proposal(connection.generation, 1)
    assert :ok = Broker.receive_envelope(broker, connection.host_id, first)
    assert :ok = Broker.receive_envelope(broker, connection.host_id, first)

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               proposal(connection.generation, 2)
             )

    assert {:error, %{"code" => "restricted"}} =
             Broker.request(
               broker,
               "session-stale-proposal",
               connection.host_id,
               "browser_attach",
               %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"}
             )
  end

  test "pending attach reserves the proposal and serializes lease mutation", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               proposal(connection.generation, 1)
             )

    parent = self()

    _caller =
      start_supervised!(
        {Task,
         fn ->
           result =
             Broker.request(
               broker,
               "session-first",
               connection.host_id,
               "browser_attach",
               %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"}
             )

           send(parent, {:first_attach, result})
         end}
      )

    assert_receive {:browser_request, _request}

    assert {:error, %{"code" => "restricted"}} =
             Broker.request(
               broker,
               "session-second",
               connection.host_id,
               "browser_attach",
               %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"}
             )

    assert :ok = Broker.disconnect(broker, connection.host_id, connection.generation)
    assert_receive {:first_attach, {:error, %{"code" => "outcome_unknown"}}}
  end

  test "reconnect finalizes in-flight work before installing the next generation", %{
    broker: broker,
    hello: hello
  } do
    first = paired_connection(broker, hello)
    parent = self()

    _caller =
      start_supervised!(
        {Task,
         fn ->
           result =
             Broker.request(broker, "session-reconnect", first.host_id, "browser_status", %{})

           send(parent, {:request_result, result})
         end}
      )

    assert_receive {:browser_request, _request}

    replacement =
      start_supervised!(
        Task.child_spec(fn -> forward(parent) end)
        |> Map.put(:id, {:replacement, System.unique_integer([:positive])})
      )

    assert {:ok, second} =
             Broker.connect(
               broker,
               %{"host_id" => first.host_id, "credential" => first.credential},
               replacement,
               hello
             )

    assert second.generation != first.generation
    assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
  end

  test "screenshot completion requires the exact server-issued one-shot receipt", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    attach!(broker, connection)
    parent = self()
    deadline = System.system_time(:millisecond) + 5_000
    params = screenshot_params("screenshot-request-1", deadline, "upload-1", "grant-1")

    _caller =
      request_task(parent, fn ->
        Broker.request(
          broker,
          "session-attached",
          connection.host_id,
          "browser_screenshot",
          params,
          request_id: "screenshot-request-1",
          deadline_ms: deadline
        )
      end)

    assert_receive {:browser_request, request}

    assert {:ok, authorization} =
             Broker.authorize_artifact(
               broker,
               connection.credential,
               "upload-1",
               "grant-1"
             )

    png = png(320, 200)

    assert {:ok, receipt} =
             Broker.store_artifact(
               broker,
               authorization.reservation_id,
               "upload-1",
               "image/png",
               png
             )

    assert {:error, %{"code" => "stale"}} =
             Broker.authorize_artifact(
               broker,
               connection.credential,
               "upload-1",
               "grant-1"
             )

    result = %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "artifact_receipt" => receipt
    }

    response =
      response(connection.generation, 3, "response-screenshot-1", request["body"], result)

    assert :ok = Broker.receive_envelope(broker, connection.host_id, response)
    assert_receive {:request_result, {:ok, %{"artifact_receipt" => ^receipt}}}

    deadline = System.system_time(:millisecond) + 5_000
    params = screenshot_params("screenshot-request-2", deadline, "upload-2", "grant-2")

    _caller =
      request_task(parent, fn ->
        Broker.request(
          broker,
          "session-attached",
          connection.host_id,
          "browser_screenshot",
          params,
          request_id: "screenshot-request-2",
          deadline_ms: deadline
        )
      end)

    assert_receive {:browser_request, request}
    forged = %{receipt | "upload_id" => "upload-2", "receipt_id" => "forged-receipt"}
    result = %{result | "artifact_receipt" => forged}

    response =
      response(connection.generation, 4, "response-screenshot-2", request["body"], result)

    assert :ok = Broker.receive_envelope(broker, connection.host_id, response)
    assert_receive {:request_result, {:error, %{"code" => "malformed_message"}}}

    assert {:error, %{"code" => "malformed_message"}} =
             Broker.request(
               broker,
               "session-attached",
               connection.host_id,
               "browser_screenshot",
               params,
               request_id: "screenshot-request-2",
               deadline_ms: deadline
             )

    refute_receive {:browser_request, _}
  end

  test "tab closure invalidates the lease without exposing stale target identity", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    attach!(broker, connection)

    closed = %{
      "protocol_version" => 1,
      "kind" => "host_event",
      "message_id" => "tab-closed-message",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => connection.generation,
      "sequence" => 3,
      "body" => %{
        "data" => %{
          "event" => "tab_closed",
          "attachment_id" => "attachment-opaque-1",
          "document_id" => "document-opaque-1"
        }
      }
    }

    assert :ok = Broker.receive_envelope(broker, connection.host_id, closed)

    assert {:ok, %{attached: false, attachment: nil}} =
             Broker.status(broker, connection.host_id, "session-attached")

    assert {:error, %{"code" => "restricted"}} =
             Broker.request(
               broker,
               "session-attached",
               connection.host_id,
               "browser_snapshot",
               %{
                 "attachment_id" => "attachment-opaque-1",
                 "document_id" => "document-opaque-1"
               }
             )
  end

  test "permission revocation invalidates the current lease", %{broker: broker, hello: hello} do
    connection = paired_connection(broker, hello)
    attach!(broker, connection)

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               invalidation(connection.generation, 3, "permission_revoked", "permission-revoked")
             )

    assert {:ok, %{attached: false, attachment: nil}} =
             Broker.status(broker, connection.host_id, "session-attached")
  end

  test "target replacement and reused Firefox tab metadata cannot revive a lease", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    attach!(broker, connection)

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               invalidation(connection.generation, 3, "target_replaced", "target-replaced")
             )

    reused =
      proposal(connection.generation, 4)
      |> put_in(["body", "data", "firefox_tab_id"], 17)

    assert :ok = Broker.receive_envelope(broker, connection.host_id, reused)

    assert {:ok, %{attached: false, attachment: nil}} =
             Broker.status(broker, connection.host_id, "session-attached")
  end

  test "duplicate terminal response replay is idempotent", %{broker: broker, hello: hello} do
    connection = paired_connection(broker, hello)
    attach!(broker, connection)
    before_count = length(Events.list_session("session-attached"))

    duplicate =
      response(
        connection.generation,
        2,
        "attach-for-screenshot-response",
        %{"request_id" => "attach-for-screenshot", "operation" => "browser_attach"},
        %{
          "attachment_id" => "attachment-opaque-1",
          "document_id" => "document-opaque-1",
          "attach_proposal_id" => "proposal-opaque-1",
          "url" => "https://example.com/",
          "title" => "Example"
        }
      )

    assert :ok = Broker.receive_envelope(broker, connection.host_id, duplicate)
    assert length(Events.list_session("session-attached")) == before_count
  end

  test "revoke resolves pending work and clears generation state", %{broker: broker, hello: hello} do
    connection = paired_connection(broker, hello)
    parent = self()

    _caller =
      request_task(parent, fn ->
        Broker.request(broker, "session-revoke", connection.host_id, "browser_status", %{})
      end)

    assert_receive {:browser_request, _}
    assert :ok = Broker.revoke(broker, connection.host_id)
    assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
    state = :sys.get_state(broker)
    assert state.requests == %{}
    assert state.grants == %{}
    assert state.proposals == %{}
  end

  test "monitored transport death finalizes pending work", %{broker: broker, hello: hello} do
    parent = self()

    transport =
      start_supervised!(
        Task.child_spec(fn -> monitored_transport(parent) end)
        |> Map.put(:id, {:transport, System.unique_integer([:positive])})
      )

    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, connection} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, transport, hello)

    _caller =
      request_task(parent, fn ->
        Broker.request(broker, "session-down", connection.host_id, "browser_status", %{})
      end)

    assert_receive {:transport_message, {:browser_request, _}}
    send(transport, :stop)
    assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
    assert {:ok, %{connected: false, attached: false}} = Broker.status(broker, connection.host_id)
  end

  test "navigation permission and wire evidence never persist URL secrets or credentials", %{
    broker: broker,
    hello: hello
  } do
    connection = paired_connection(broker, hello)
    attach!(broker, connection)
    parent = self()
    secret = "QUERY-CREDENTIAL-SENTINEL"
    fragment = "FRAGMENT-CREDENTIAL-SENTINEL"
    url = "https://example.com/safe?token=#{secret}##{fragment}"

    _caller =
      request_task(parent, fn ->
        Broker.request(
          broker,
          "session-attached",
          connection.host_id,
          "browser_navigate",
          %{
            "attachment_id" => "attachment-opaque-1",
            "document_id" => "document-opaque-1",
            "url" => url
          }
        )
      end)

    assert_receive {:browser_request, _}
    persisted = inspect(Events.list_session("session-attached"))
    refute persisted =~ secret
    refute persisted =~ fragment
    refute persisted =~ connection.credential
    assert persisted =~ "REDACTED"
    assert :ok = Broker.disconnect(broker, connection.host_id, connection.generation)
    assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
  end

  defp paired_connection(broker, hello) do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, connection} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    connection
  end

  defp attach!(broker, connection) do
    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               proposal(connection.generation, 1)
             )

    parent = self()

    _caller =
      request_task(parent, fn ->
        Broker.request(
          broker,
          "session-attached",
          connection.host_id,
          "browser_attach",
          %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"},
          request_id: "attach-for-screenshot"
        )
      end)

    assert_receive {:browser_request, request}

    result = %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "attach_proposal_id" => "proposal-opaque-1",
      "url" => "https://example.com/",
      "title" => "Example"
    }

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               response(
                 connection.generation,
                 2,
                 "attach-for-screenshot-response",
                 request["body"],
                 result
               )
             )

    assert_receive {:request_result, {:ok, _result}}
  end

  defp screenshot_params(request_id, deadline, upload_id, grant_ref) do
    expires_at = deadline |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "artifact_upload" => %{
        "upload_id" => upload_id,
        "grant_ref" => grant_ref,
        "request_id" => request_id,
        "max_bytes" => 1_000,
        "media_types" => ["image/png"],
        "expires_at" => expires_at,
        "deadline_ms" => deadline
      }
    }
  end

  defp png(width, height),
    do:
      <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", width::32, height::32, 8, 6, 0, 0, 0,
        0::32>>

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

  defp invalidation(generation, sequence, event, message_id) do
    %{
      "protocol_version" => 1,
      "kind" => "host_event",
      "message_id" => message_id,
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => sequence,
      "body" => %{
        "data" => %{
          "event" => event,
          "attachment_id" => "attachment-opaque-1",
          "document_id" => "document-opaque-1"
        }
      }
    }
  end

  defp monitored_transport(parent) do
    receive do
      :stop ->
        :ok

      message ->
        send(parent, {:transport_message, message})
        monitored_transport(parent)
    end
  end

  defp proposal(generation, sequence) do
    %{
      "protocol_version" => 1,
      "kind" => "host_event",
      "message_id" => "message-proposal-#{sequence}",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => sequence,
      "body" => %{
        "data" => %{
          "event" => "attach_proposed",
          "attach_proposal_id" => "proposal-opaque-#{sequence}",
          "url" => "https://example.com/",
          "title" => "Example"
        }
      }
    }
  end

  defp forward(parent) do
    receive do
      message ->
        send(parent, message)
        forward(parent)
    end
  end

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
