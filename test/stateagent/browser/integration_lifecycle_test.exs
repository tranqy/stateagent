defmodule Stateagent.Browser.IntegrationLifecycleTest do
  use Stateagent.DataCase, async: false

  import Phoenix.ChannelTest
  import Phoenix.ConnTest, except: [connect: 2]
  import Plug.Conn, except: [push: 3]

  alias Stateagent.Browser.{Broker, Operations, Protocol}
  alias Stateagent.Events
  alias Stateagent.Events.{Event, Sessions}

  @endpoint StateagentWeb.Endpoint
  @assert_timeout 2_000
  @session "session-lifecycle"

  test "pairing joins the real channel and the welcome echoes the capability hash" do
    hello = fixture!("hello")
    connection = paired_connection(hello)

    assert is_binary(connection.credential)
    welcome = connection.welcome
    assert {:ok, ^welcome} = Protocol.validate(welcome)
    assert welcome["body"]["accepted_protocol_version"] == 1
    assert welcome["body"]["capability_hash"] == hello["body"]["capabilities"]["capability_hash"]

    assert {:ok, status} = Broker.status(connection.host_id)
    assert status.connected and not status.attached

    [connected] = Events.list_session("browser-host:#{connection.host_id}")
    assert connected.type == "browser.host.connected"
    assert connected.payload["host_id"] == connection.host_id
    assert connected.payload["connection_generation"] == connection.generation

    assert connected.payload["capabilities"]["capability_hash"] ==
             welcome["body"]["capability_hash"]

    leave_channel!(connection)
  end

  test "attach proposal leases the target and the attach completes with causal events" do
    connection = paired_connection(fixture!("hello"))
    push_attach_proposal!(connection, 1, "proposal-opaque-1")

    host_events = Events.list_session("browser-host:#{connection.host_id}")

    assert Enum.map(host_events, & &1.type) == [
             "browser.host.connected",
             "browser.attachment.changed"
           ]

    proposed = List.last(host_events)
    assert proposed.payload["state"] == "proposed"
    assert proposed.payload["attach_proposal_id"] == "proposal-opaque-1"
    assert proposed.payload["target"]["url"] == "https://example.com/"
    assert proposed.payload["target"]["title"] == "Example"

    {request_id, envelope} =
      request!(connection, "browser_attach", %{
        "user_gesture" => true,
        "attach_proposal_id" => "proposal-opaque-1"
      })

    assert envelope["protocol_version"] == 1
    assert envelope["kind"] == "request"
    assert envelope["connection_generation"] == connection.generation

    result = %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "attach_proposal_id" => "proposal-opaque-1",
      "url" => "https://example.com/",
      "title" => "Example"
    }

    respond!(connection, 2, envelope, result)

    assert {:ok, status} = Broker.status(Broker, connection.host_id, @session)
    assert status.attached
    assert status.attachment.session_id == @session
    assert status.attachment.attachment_id == "attachment-opaque-1"
    assert status.attachment.document_id == "document-opaque-1"

    assert [permission, started, outbound, inbound, completed, attached] =
             Events.list_session(@session)

    assert permission.type == "permission.check"
    assert permission.payload["decision"] == "allowed"
    assert permission.payload["operation"] == "browser_attach"
    assert permission.correlation_id == request_id
    assert started.type == "browser.request.started"
    assert started.causation_id == permission.event_id
    assert outbound.type == "browser.wire"
    assert outbound.payload["direction"] == "outbound"
    assert inbound.type == "browser.wire"
    assert inbound.payload["direction"] == "inbound"
    assert completed.type == "browser.request.completed"
    assert completed.causation_id == started.event_id
    assert completed.payload["result"]["attachment_id"] == "attachment-opaque-1"
    assert attached.type == "browser.attachment.changed"
    assert attached.payload["state"] == "attached"
    assert attached.payload["attachment_id"] == "attachment-opaque-1"

    leave_channel!(connection)
  end

  # The IEx steps in docs/browser-host-operator-guide.md, with the extension's
  # side played by the test.
  test "the operator guide's IEx steps attach a tab and take a snapshot" do
    connection = paired_connection(fixture!("hello"))
    push_attach_proposal!(connection, 1, "proposal-opaque-1")

    %{payload: %{"host_id" => host_id, "attach_proposal_id" => proposal_id}} =
      Enum.find(Sessions.recent_events(50), &(&1.payload["state"] == "proposed"))

    assert host_id == connection.host_id

    attach =
      async_request(fn ->
        Broker.request("browser-test", host_id, "browser_attach", %{
          "user_gesture" => true,
          "attach_proposal_id" => proposal_id
        })
      end)

    assert_push "envelope", %{"body" => %{"operation" => "browser_attach"}} = envelope

    respond!(connection, 2, envelope, %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "attach_proposal_id" => proposal_id,
      "url" => "https://example.com/",
      "title" => "Example"
    })

    assert {:ok, tab} = Task.await(attach)
    target = Map.take(tab, ["attachment_id", "document_id"])

    snapshot =
      async_request(fn ->
        Broker.request("browser-test", host_id, "browser_snapshot", target)
      end)

    assert_push "envelope", %{"body" => %{"operation" => "browser_snapshot"}} = envelope

    respond!(
      connection,
      3,
      envelope,
      Map.merge(target, %{
        "fidelity" => "dom_aria_derived",
        "truncated" => false,
        "nodes" => [],
        "inaccessible_frames" => []
      })
    )

    assert {:ok, %{"fidelity" => "dom_aria_derived"}} = Task.await(snapshot)

    leave_channel!(connection)
  end

  test "browser_status reflects the attached lease" do
    connection = paired_connection(fixture!("hello"))
    attach!(connection)

    {request_id, envelope} = request!(connection, "browser_status", %{})

    result = %{
      "connection_status" => "connected",
      "attached" => true,
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1"
    }

    respond!(connection, 3, envelope, result)

    assert {:ok, status} = Broker.status(Broker, connection.host_id, @session)
    assert status.attached
    assert status.attachment.document_id == "document-opaque-1"

    events = Events.list_session(@session)

    completed =
      Enum.find(events, fn event ->
        event.type == "browser.request.completed" and
          event.payload["operation"] == "browser_status"
      end)

    assert completed.correlation_id == request_id
    assert completed.payload["result"]["attached"] == true

    assert Enum.any?(events, fn event ->
             event.type == "permission.check" and
               event.payload["decision"] == "allowed" and
               event.payload["operation"] == "browser_status"
           end)

    leave_channel!(connection)
  end

  test "navigation rotates the document identity and redacts url secrets" do
    connection = paired_connection(fixture!("hello"))
    attach!(connection)
    secret = "NAV-QUERY-SECRET-SENTINEL"

    {_id, envelope} =
      request!(connection, "browser_navigate", %{
        "attachment_id" => "attachment-opaque-1",
        "document_id" => "document-opaque-1",
        "url" => "https://example.com/next?token=#{secret}"
      })

    result = %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-2",
      "url" => "https://example.com/next"
    }

    respond!(connection, 3, envelope, result)
    assert result["document_id"] != "document-opaque-1"

    assert {:ok, status} = Broker.status(Broker, connection.host_id, @session)
    assert status.attachment.document_id == "document-opaque-2"

    events = Events.list_session(@session)

    completed =
      Enum.find(events, fn event ->
        event.type == "browser.request.completed" and
          event.payload["operation"] == "browser_navigate"
      end)

    assert completed.payload["result"]["document_id"] == "document-opaque-2"

    persisted = inspect(events)
    refute persisted =~ secret
    assert persisted =~ "REDACTED"

    leave_channel!(connection)
  end

  test "snapshot result matches the bounded dom_aria_derived shape" do
    connection = paired_connection(fixture!("hello"))
    attach!(connection)

    {_id, envelope} =
      request!(connection, "browser_snapshot", %{
        "attachment_id" => "attachment-opaque-1",
        "document_id" => "document-opaque-1"
      })

    result = %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "fidelity" => "dom_aria_derived",
      "truncated" => false,
      "nodes" => [
        %{"ref" => "node-1", "role" => "document", "name" => "Example Domain", "depth" => 0}
      ],
      "inaccessible_frames" => []
    }

    assert :ok = Operations.validate_result("browser_snapshot", result)
    respond!(connection, 3, envelope, result)

    completed =
      Enum.find(Events.list_session(@session), fn event ->
        event.type == "browser.request.completed" and
          event.payload["operation"] == "browser_snapshot"
      end)

    assert completed.payload["result"]["fidelity"] == "dom_aria_derived"
    assert completed.payload["result"]["truncated"] == false
    assert completed.payload["result"]["nodes"] == result["nodes"]

    leave_channel!(connection)
  end

  test "screenshot uploads bytes through the server-issued grant and completes with a reference" do
    connection = paired_connection(fixture!("hello"))
    attach!(connection)

    deadline = System.system_time(:millisecond) + 10_000
    request_id = "request-screenshot-1"
    params = screenshot_params("upload-lifecycle-1", "grant-lifecycle-1", request_id, deadline)

    {_id, envelope} =
      request!(connection, "browser_screenshot", params,
        request_id: request_id,
        deadline_ms: deadline
      )

    png = png(64, 32)

    upload_conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{connection.credential}")
      |> put_req_header("content-type", "image/png")
      |> put_req_header("x-artifact-grant-ref", "grant-lifecycle-1")
      |> put("/browser/artifacts/upload-lifecycle-1", png)

    assert %{"artifact_receipt" => receipt} = json_response(upload_conn, 200)
    assert {receipt["width"], receipt["height"]} == {64, 32}
    assert receipt["upload_id"] == "upload-lifecycle-1"
    assert receipt["byte_size"] == byte_size(png)
    assert is_binary(receipt["artifact_ref"])

    replay_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{connection.credential}")
      |> put_req_header("content-type", "image/png")
      |> put_req_header("x-artifact-grant-ref", "grant-lifecycle-1")
      |> put("/browser/artifacts/upload-lifecycle-1", png)

    assert %{"error" => %{"code" => "stale"}} = json_response(replay_conn, 403)

    result = %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "artifact_receipt" => receipt
    }

    respond!(connection, 3, envelope, result)

    events = Events.list_session(@session)

    stored = Enum.find(events, &(&1.type == "browser.artifact.stored"))
    assert stored.payload["request_id"] == request_id
    assert stored.payload["artifact_receipt"]["artifact_ref"] == receipt["artifact_ref"]
    assert stored.payload["artifact_receipt"]["sha256"] == receipt["sha256"]

    assert %{event_count: count} = Sessions.materialized_summary(@session)
    assert count == length(events)

    completed =
      Enum.find(events, fn event ->
        event.type == "browser.request.completed" and
          event.payload["operation"] == "browser_screenshot"
      end)

    assert completed.payload["result"]["artifact_receipt"]["artifact_ref"] ==
             receipt["artifact_ref"]

    get_conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{connection.credential}")
      |> get("/browser/artifacts/#{receipt["artifact_ref"]}")

    assert get_conn.status == 200
    assert get_conn.resp_body == png

    leave_channel!(connection)
  end

  test "detach clears the lease and leaving the channel disconnects the host" do
    connection = paired_connection(fixture!("hello"))
    attach!(connection)

    {_id, envelope} =
      request!(connection, "browser_detach", %{"attachment_id" => "attachment-opaque-1"})

    respond!(connection, 3, envelope, %{
      "attachment_id" => "attachment-opaque-1",
      "detached" => true
    })

    assert {:ok, status} = Broker.status(Broker, connection.host_id, @session)
    refute status.attached
    assert status.attachment == nil

    assert Enum.any?(Events.list_session(@session), fn event ->
             event.type == "browser.attachment.changed" and event.payload["state"] == "detached"
           end)

    leave_channel!(connection)
  end

  defp paired_connection(hello) do
    {:ok, pairing} = Broker.issue_pairing()

    {:ok, socket} = connect(StateagentWeb.BrowserSocket, %{})
    join = %{"auth" => %{"pairing_code" => pairing.pairing_code}, "hello" => hello}

    assert {:ok, reply, socket} = subscribe_and_join(socket, "browser:host", join)
    assert is_binary(reply["credential"])

    %{
      socket: socket,
      host_id: reply["host_id"],
      credential: reply["credential"],
      generation: reply["welcome"]["connection_generation"],
      welcome: reply["welcome"]
    }
  end

  defp push_attach_proposal!(connection, sequence, proposal_id) do
    ref =
      push(connection.socket, "envelope", %{
        "protocol_version" => 1,
        "kind" => "host_event",
        "message_id" => "host-proposal-#{sequence}-#{System.unique_integer([:positive])}",
        "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "connection_generation" => connection.generation,
        "sequence" => sequence,
        "body" => %{
          "data" => %{
            "event" => "attach_proposed",
            "attach_proposal_id" => proposal_id,
            "url" => "https://example.com/",
            "title" => "Example"
          }
        }
      })

    assert_reply ref, :ok
  end

  defp request!(connection, operation, params, opts \\ []) do
    parent = self()

    request_id =
      Keyword.get_lazy(opts, :request_id, fn ->
        "request-#{operation}-#{System.unique_integer([:positive])}"
      end)

    deadline = Keyword.get(opts, :deadline_ms, System.system_time(:millisecond) + 10_000)

    _caller =
      start_supervised!(
        Task.child_spec(fn ->
          result =
            Broker.request(Broker, @session, connection.host_id, operation, params,
              request_id: request_id,
              deadline_ms: deadline
            )

          send(parent, {:request_result, request_id, result})
        end)
        |> Map.put(:id, {:request, System.unique_integer([:positive])})
      )

    assert_push(
      "envelope",
      %{"body" => %{"request_id" => ^request_id, "operation" => ^operation}} = envelope,
      @assert_timeout
    )

    {request_id, envelope}
  end

  # Reports its result the way respond!/4 expects.
  defp async_request(fun) do
    parent = self()

    Task.async(fn ->
      result = fun.()
      send(parent, {:request_result, nil, result})
      result
    end)
  end

  defp respond!(connection, sequence, request_envelope, result) do
    body = request_envelope["body"]

    response = %{
      "protocol_version" => 1,
      "kind" => "response",
      "message_id" => "response-#{sequence}-#{System.unique_integer([:positive])}",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => connection.generation,
      "sequence" => sequence,
      "body" => %{
        "request_id" => body["request_id"],
        "operation" => body["operation"],
        "result" => result
      }
    }

    assert :ok = Broker.receive_envelope(connection.host_id, response)
    assert_receive {:request_result, _id, {:ok, ^result}}, @assert_timeout
    response
  end

  defp attach!(connection) do
    push_attach_proposal!(connection, 1, "proposal-opaque-1")

    {_id, envelope} =
      request!(connection, "browser_attach", %{
        "user_gesture" => true,
        "attach_proposal_id" => "proposal-opaque-1"
      })

    respond!(connection, 2, envelope, %{
      "attachment_id" => "attachment-opaque-1",
      "document_id" => "document-opaque-1",
      "attach_proposal_id" => "proposal-opaque-1",
      "url" => "https://example.com/",
      "title" => "Example"
    })

    :ok
  end

  defp leave_channel!(connection) do
    Events.subscribe_session("browser-host:#{connection.host_id}")
    Process.unlink(connection.socket.channel_pid)
    leave(connection.socket)

    assert_receive {:stateagent_event, %Event{type: "browser.host.disconnected"}},
                   @assert_timeout

    assert Enum.any?(Events.list_session("browser-host:#{connection.host_id}"), fn event ->
             event.type == "browser.host.disconnected"
           end)
  end

  defp screenshot_params(upload_id, grant_ref, request_id, deadline) do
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

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
