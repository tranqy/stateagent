defmodule Stateagent.Browser.BrokerFakeClockTest do
  @moduledoc """
  Encodes the timing-sensitive protocol facts discovered during an
  integrated Firefox pass against a controllable clock, so they never require
  live human coordination to verify again:

  - `deadline_ms` is absolute epoch milliseconds; a past deadline fails fast
    with zero spine events as `invalid_deadline`.
  - Attach proposals expire broker-side after 30 seconds; expiry denies the
    attach as `proposal_expired` while the `permission.check` event records the
    real reason.
  - Pairing codes expire after their ttl and rejections are structured.
  - An unanswered request times out with a causally linked failure event and a
    cancel pushed to the host.
  - Artifact grants die with their deadline: authorization succeeds while
    active and reports `timed_out` once expired.
  - Malformed request params surface as precise param codes (`missing_grant`,
    `malformed_params`) while the host stays connected.
  """

  use Stateagent.DataCase, async: false

  alias Stateagent.Browser.Broker
  alias Stateagent.Events

  @epoch_ms 1_757_000_000_000

  setup do
    name = Module.concat(__MODULE__, "Broker#{System.unique_integer([:positive])}")
    table = :"fake_clock#{System.unique_integer([:positive])}"
    :ets.new(table, [:named_table, :public, :set])
    :ets.insert(table, {:now_ms, @epoch_ms})

    broker = start_supervised!({Broker, name: name, now: fake_clock(table)})

    %{broker: broker, clock: table, hello: fixture!("hello")}
  end

  describe "absolute epoch deadlines" do
    test "a past deadline_ms fails fast with zero spine events, a clock-relative deadline dispatches and completes",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-deadline-trap"

      assert {:error, %{"code" => "invalid_deadline"}} =
               Broker.request(broker, session, connection.host_id, "browser_status", %{},
                 request_id: "request-epoch-1970",
                 deadline_ms: 20_000
               )

      refute_received {:browser_request, _}
      assert Events.list_session(session) == []

      deadline = fake_now(clock) + 5_000

      request_task(self(), fn ->
        Broker.request(broker, session, connection.host_id, "browser_status", %{},
          request_id: "request-proper-deadline",
          deadline_ms: deadline
        )
      end)

      assert_receive {:browser_request, request}
      assert request["body"]["request_id"] == "request-proper-deadline"
      assert request["body"]["deadline_ms"] == deadline

      assert :ok =
               Broker.receive_envelope(
                 broker,
                 connection.host_id,
                 response(
                   connection.generation,
                   1,
                   "response-proper-deadline",
                   request["body"],
                   %{
                     "connection_status" => "connected",
                     "attached" => false
                   }
                 )
               )

      assert_receive {:request_result, {:ok, %{"connection_status" => "connected"}}}

      assert Enum.any?(Events.list_session(session), fn event ->
               event.type == "browser.request.completed"
             end)
    end
  end

  describe "attach proposal expiry" do
    test "a proposal still attaches just before its 30 second broker-side expiry",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)

      assert :ok =
               Broker.receive_envelope(
                 broker,
                 connection.host_id,
                 proposal(connection.generation, 1)
               )

      advance!(clock, 29_000)
      session = "session-proposal-window"

      request_task(self(), fn ->
        Broker.request(
          broker,
          session,
          connection.host_id,
          "browser_attach",
          %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"},
          request_id: "request-attach-in-window"
        )
      end)

      assert_receive {:browser_request, request}

      assert :ok =
               Broker.receive_envelope(
                 broker,
                 connection.host_id,
                 response(
                   connection.generation,
                   2,
                   "response-attach-in-window",
                   request["body"],
                   %{
                     "attachment_id" => "attachment-opaque-1",
                     "document_id" => "document-opaque-1",
                     "attach_proposal_id" => "proposal-opaque-1",
                     "url" => "https://example.com/",
                     "title" => "Example"
                   }
                 )
               )

      assert_receive {:request_result, {:ok, %{"document_id" => "document-opaque-1"}}}
    end

    test "an expired proposal denies the attach as proposal_expired while the permission check records the real reason",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)

      assert :ok =
               Broker.receive_envelope(
                 broker,
                 connection.host_id,
                 proposal(connection.generation, 1)
               )

      advance!(clock, 30_001)
      session = "session-proposal-expired"

      assert {:error, %{"code" => "proposal_expired"}} =
               Broker.request(
                 broker,
                 session,
                 connection.host_id,
                 "browser_attach",
                 %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"},
                 request_id: "request-attach-expired"
               )

      refute_received {:browser_request, _}

      assert [permission] = Events.list_session(session)
      assert permission.type == "permission.check"
      assert permission.payload["decision"] == "denied"
      assert permission.payload["operation"] == "browser_attach"
      assert permission.payload["reason"] == "attach_proposal_expired"
      assert permission.correlation_id == "request-attach-expired"
    end

    test "an attach without any proposal denies as restricted while the permission check records the real reason",
         %{broker: broker, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-proposal-missing"

      assert {:error, %{"code" => "restricted"}} =
               Broker.request(
                 broker,
                 session,
                 connection.host_id,
                 "browser_attach",
                 %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"},
                 request_id: "request-attach-no-proposal"
               )

      refute_received {:browser_request, _}

      assert [permission] = Events.list_session(session)
      assert permission.type == "permission.check"
      assert permission.payload["decision"] == "denied"
      assert permission.payload["reason"] == "attach_proposal_required"
    end
  end

  describe "pairing ttl" do
    test "a pairing code past its ttl is unauthorized, consumed, and recorded as a structured rejection",
         %{broker: broker, clock: clock, hello: hello} do
      {:ok, pairing} = Broker.issue_pairing(broker)
      advance!(clock, 120_001)

      assert {:error, :unauthorized} =
               Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

      assert {:error, :unauthorized} =
               Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

      rejections = Events.list_session("browser-host:rejected")
      assert length(rejections) == 2

      assert Enum.all?(rejections, fn rejection ->
               rejection.type == "browser.host.rejected" and
                 rejection.payload["reason"] == "authentication_or_protocol"
             end)
    end
  end

  describe "in-flight deadlines" do
    test "an unanswered request times out, records a causally linked failure and cancels at the host",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-inflight-deadline"
      deadline = fake_now(clock) + 25

      request_task(self(), fn ->
        Broker.request(broker, session, connection.host_id, "browser_status", %{},
          request_id: "request-inflight",
          deadline_ms: deadline
        )
      end)

      assert_receive {:browser_request, request}
      assert request["body"]["deadline_ms"] == deadline

      assert_receive {:request_result, {:error, %{"code" => "timed_out"}}}, 2_000
      assert_received {:browser_cancel, "request-inflight"}

      assert [permission, started, wire, failed] = Events.list_session(session)
      assert permission.type == "permission.check"
      assert permission.payload["decision"] == "allowed"
      assert started.type == "browser.request.started"
      assert wire.type == "browser.wire"
      assert wire.payload["direction"] == "outbound"
      assert wire.causation_id == started.event_id
      assert failed.type == "browser.request.failed"
      assert failed.causation_id == started.event_id
      assert failed.correlation_id == "request-inflight"
      assert failed.payload["error"]["code"] == "timed_out"
      assert failed.payload["operation"] == "browser_status"
    end
  end

  describe "artifact grant deadlines" do
    test "authorization succeeds while the grant deadline is active",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-grant-active"
      attach!(broker, connection, session)
      deadline = fake_now(clock) + 30_000

      request_task(self(), fn ->
        Broker.request(
          broker,
          session,
          connection.host_id,
          "browser_screenshot",
          screenshot_params("request-shot-active", deadline, "upload-active", "grant-active"),
          request_id: "request-shot-active",
          deadline_ms: deadline
        )
      end)

      assert_receive {:browser_request, _}

      assert {:ok, %{reservation_id: reservation_id, max_bytes: 1_000}} =
               Broker.authorize_artifact(
                 broker,
                 connection.credential,
                 "upload-active",
                 "grant-active"
               )

      assert is_binary(reservation_id)

      assert :ok = Broker.disconnect(broker, connection.host_id, connection.generation)
      assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
    end

    test "authorization after the grant deadline reports timed_out",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-grant-expired"
      attach!(broker, connection, session)
      deadline = fake_now(clock) + 30_000

      request_task(self(), fn ->
        Broker.request(
          broker,
          session,
          connection.host_id,
          "browser_screenshot",
          screenshot_params("request-shot-expired", deadline, "upload-expired", "grant-expired"),
          request_id: "request-shot-expired",
          deadline_ms: deadline
        )
      end)

      assert_receive {:browser_request, _}
      advance!(clock, 30_001)

      assert {:error, %{"code" => "timed_out"}} =
               Broker.authorize_artifact(
                 broker,
                 connection.credential,
                 "upload-expired",
                 "grant-expired"
               )

      assert :ok = Broker.disconnect(broker, connection.host_id, connection.generation)
      assert_receive {:request_result, {:error, %{"code" => "outcome_unknown"}}}
    end
  end

  describe "malformed params report precise codes" do
    test "screenshot without an artifact grant reports missing_grant while the host stays connected",
         %{broker: broker, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-malformed-grant"
      attach!(broker, connection, session)

      assert {:error, %{"code" => "missing_grant", "details" => %{"detail" => detail}}} =
               Broker.request(
                 broker,
                 session,
                 connection.host_id,
                 "browser_screenshot",
                 %{
                   "attachment_id" => "attachment-opaque-1",
                   "document_id" => "document-opaque-1"
                 },
                 request_id: "request-without-grant"
               )

      assert detail == "invalid operation parameters"
      assert {:ok, %{connected: true, attached: true}} = Broker.status(broker, connection.host_id)
      refute_received {:browser_request, _}

      refute Enum.any?(Events.list_session(session), fn event ->
               event.correlation_id == "request-without-grant"
             end)
    end

    test "an artifact upload deadline mismatched with the request deadline reports malformed_params",
         %{broker: broker, clock: clock, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-malformed-deadline"
      attach!(broker, connection, session)
      deadline = fake_now(clock) + 30_000

      params =
        screenshot_params("request-shot-mismatch", deadline, "upload-mismatch", "grant-mismatch")
        |> put_in(["artifact_upload", "deadline_ms"], deadline + 1)

      assert {:error,
              %{
                "code" => "malformed_params",
                "details" => %{"detail" => "artifact upload expiry must match request deadline"}
              }} =
               Broker.request(broker, session, connection.host_id, "browser_screenshot", params,
                 request_id: "request-shot-mismatch",
                 deadline_ms: deadline
               )

      assert {:ok, %{connected: true}} = Broker.status(broker, connection.host_id)
      refute_received {:browser_request, _}

      refute Enum.any?(Events.list_session(session), fn event ->
               event.correlation_id == "request-shot-mismatch"
             end)
    end

    test "attach with a nil proposal id reports malformed_params while the host stays connected",
         %{broker: broker, hello: hello} do
      connection = paired_connection(broker, hello)
      session = "session-malformed-attach"

      assert {:error, %{"code" => "malformed_params"}} =
               Broker.request(
                 broker,
                 session,
                 connection.host_id,
                 "browser_attach",
                 %{"user_gesture" => true, "attach_proposal_id" => nil},
                 request_id: "request-nil-proposal"
               )

      assert {:ok, %{connected: true}} = Broker.status(broker, connection.host_id)
      assert Events.list_session(session) == []
    end
  end

  defp fake_clock(table), do: fn :millisecond -> :ets.lookup_element(table, :now_ms, 2) end

  defp fake_now(table), do: :ets.lookup_element(table, :now_ms, 2)

  defp advance!(table, ms) do
    :ets.update_element(table, :now_ms, {2, fake_now(table) + ms})
  end

  defp paired_connection(broker, hello) do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, connection} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    connection
  end

  defp attach!(broker, connection, session) do
    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               proposal(connection.generation, 1)
             )

    request_task(self(), fn ->
      Broker.request(
        broker,
        session,
        connection.host_id,
        "browser_attach",
        %{"user_gesture" => true, "attach_proposal_id" => "proposal-opaque-1"},
        request_id: "attach-for-screenshot"
      )
    end)

    assert_receive {:browser_request, request}

    assert :ok =
             Broker.receive_envelope(
               broker,
               connection.host_id,
               response(
                 connection.generation,
                 2,
                 "attach-for-screenshot-response",
                 request["body"],
                 %{
                   "attachment_id" => "attachment-opaque-1",
                   "document_id" => "document-opaque-1",
                   "attach_proposal_id" => "proposal-opaque-1",
                   "url" => "https://example.com/",
                   "title" => "Example"
                 }
               )
             )

    assert_receive {:request_result, {:ok, %{"attachment_id" => "attachment-opaque-1"}}}

    assert {:ok, %{attached: true}} = Broker.status(broker, connection.host_id)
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

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
