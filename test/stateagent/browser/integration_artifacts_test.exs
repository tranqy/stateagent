defmodule Stateagent.Browser.IntegrationArtifactsTest do
  use Stateagent.DataCase, async: false

  @endpoint StateagentWeb.Endpoint

  import Phoenix.ConnTest
  import Plug.Conn

  alias Stateagent.Browser.{Artifact, Artifacts, Broker, Operations}
  alias Stateagent.Events
  alias Stateagent.Events.Event

  @marker "STATEAGENT-ARTIFACT-BYTES-9c4f7e21a1b2"
  @session "session-integration-artifacts"
  @attachment "attachment-integration"
  @document "document-integration"

  test "happy path: bounded upload, receipt, completion, immutable artifact row, exact stored event" do
    c = connected_connection()

    request =
      begin_screenshot(Broker, c, "upload-happy", "grant-happy", 1_000, "screenshot-happy")

    png = png(64, 32)
    png_size = byte_size(png)

    conn = upload_conn("upload-happy", "grant-happy", "image/png", png, c.credential)
    assert %{"artifact_receipt" => receipt} = body = json_response(conn, 200)
    assert MapSet.new(Map.keys(body)) == MapSet.new(["artifact_receipt"])

    assert %{
             "receipt_id" => receipt_id,
             "artifact_ref" => artifact_ref,
             "upload_id" => "upload-happy",
             "media_type" => "image/png",
             "byte_size" => ^png_size,
             "sha256" => sha256,
             "width" => 64,
             "height" => 32
           } = receipt

    assert MapSet.new(Map.keys(receipt)) ==
             MapSet.new(
               ~w(receipt_id artifact_ref upload_id media_type byte_size sha256 width height)
             )

    assert is_binary(receipt_id)
    assert String.starts_with?(artifact_ref, "browser-artifact-")
    assert sha256 == Base.encode16(:crypto.hash(:sha256, png), case: :lower)

    result = %{
      "attachment_id" => @attachment,
      "document_id" => @document,
      "artifact_receipt" => receipt
    }

    assert :ok =
             Broker.receive_envelope(
               Broker,
               c.host_id,
               response(c.generation, 3, "screenshot-happy-response", request, result)
             )

    assert_receive {:request_result, {:ok, %{"artifact_receipt" => ^receipt}}}

    artifact = Artifacts.get(artifact_ref)
    assert %Artifact{} = artifact
    assert artifact.bytes == png
    assert artifact.sha256 == sha256
    assert artifact.byte_size == byte_size(png)
    assert artifact.media_type == "image/png"
    assert artifact.width == 64
    assert artifact.height == 32
    assert artifact.host_id == c.host_id
    assert artifact.connection_generation == c.generation
    assert artifact.session_id == @session
    assert artifact.request_id == "screenshot-happy"

    events = Events.list_session(@session)

    assert %Event{} =
             stored = Enum.find(events, &(&1.type == "browser.artifact.stored"))

    assert %Event{} =
             started =
             Enum.find(
               events,
               &(&1.type == "browser.request.started" and
                   &1.payload["request_id"] == "screenshot-happy")
             )

    assert artifact.causation_id == started.event_id
    assert stored.correlation_id == "screenshot-happy"
    assert stored.causation_id == started.event_id
    assert map_size(stored.payload) == 4

    assert %{
             "host_id" => host_id,
             "connection_generation" => generation,
             "request_id" => "screenshot-happy",
             "artifact_receipt" => ^receipt
           } = stored.payload

    assert host_id == c.host_id
    assert generation == c.generation
  end

  test "boundedness: controller rejects bytes beyond the grant max_bytes and broker re-checks" do
    c = connected_connection()
    request = begin_screenshot(Broker, c, "upload-cap", "grant-cap", 1_000, "screenshot-cap")

    oversized = marked_png(64, 32, String.duplicate(@marker, 50))
    assert byte_size(oversized) > 1_000

    conn = upload_conn("upload-cap", "grant-cap", "image/png", oversized, c.credential)
    assert %{"error" => %{"code" => "artifact_too_large"}} = json_response(conn, 413)

    refute Enum.any?(Events.list_session(@session), &(&1.type == "browser.artifact.stored"))

    fail_pending(Broker, c, request, 3)

    request2 =
      begin_screenshot(Broker, c, "upload-cap2", "grant-cap2", 1_000, "screenshot-cap2")

    assert {:ok, authorization} =
             Broker.authorize_artifact(Broker, c.credential, "upload-cap2", "grant-cap2")

    assert {:error, %{"code" => "artifact_too_large"}} =
             Broker.store_artifact(
               Broker,
               authorization.reservation_id,
               "upload-cap2",
               "image/png",
               oversized
             )

    fail_pending(Broker, c, request2, 4)
  end

  test "boundedness: grant expired past the request deadline rejects authorization" do
    clock = start_clock()
    broker = start_broker(clock)
    c = connected_connection(broker)

    deadline = now_ms(clock) + 5_000

    request =
      begin_screenshot(
        broker,
        c,
        "upload-expired",
        "grant-expired",
        1_000,
        "screenshot-expired",
        deadline
      )

    advance_clock!(clock, 10_000)

    assert {:error, %{"code" => "timed_out"}} =
             Broker.authorize_artifact(broker, c.credential, "upload-expired", "grant-expired")

    assert {:error, %{"code" => "malformed_message"}} =
             Broker.store_artifact(
               broker,
               "reservation-forged",
               "upload-expired",
               "image/png",
               png(64, 32)
             )

    error = structured("malformed_message")

    assert :ok =
             Broker.receive_envelope(
               broker,
               c.host_id,
               error_response(c.generation, 3, "expired-response", request, error)
             )

    assert_receive {:request_result, {:error, %{"code" => "malformed_message"}}}
  end

  test "boundedness: grant is single use across authorization and upload" do
    c = connected_connection()
    request = begin_screenshot(Broker, c, "upload-once", "grant-once", 1_000, "screenshot-once")

    png = png(64, 32)
    conn = upload_conn("upload-once", "grant-once", "image/png", png, c.credential)
    assert %{"artifact_receipt" => %{"artifact_ref" => artifact_ref}} = json_response(conn, 200)
    assert %Artifact{} = Artifacts.get(artifact_ref)

    replay = upload_conn("upload-once", "grant-once", "image/png", png, c.credential)
    assert %{"error" => %{"code" => "stale"}} = json_response(replay, 403)

    assert {:error, %{"code" => "stale"}} =
             Broker.authorize_artifact(Broker, c.credential, "upload-once", "grant-once")

    fail_pending(Broker, c, request, 3)
  end

  test "boundedness: wrong grant_ref cannot authorize the upload" do
    c = connected_connection()
    request = begin_screenshot(Broker, c, "upload-ref", "grant-right", 1_000, "screenshot-ref")

    conn = upload_conn("upload-ref", "grant-wrong", "image/png", png(64, 32), c.credential)
    assert %{"error" => %{"code" => "stale"}} = json_response(conn, 403)

    refute Enum.any?(Events.list_session(@session), &(&1.type == "browser.artifact.stored"))

    fail_pending(Broker, c, request, 3)
  end

  test "receipt correlation: executor receipt must equal the server-issued receipt" do
    c = connected_connection()

    first =
      begin_screenshot(
        Broker,
        c,
        "upload-receipt-a",
        "grant-receipt-a",
        1_000,
        "screenshot-receipt-a"
      )

    forged_from_nothing = %{
      "receipt_id" => "forged-receipt-a",
      "artifact_ref" => "browser-artifact-forgeda",
      "upload_id" => "upload-receipt-a",
      "media_type" => "image/png",
      "byte_size" => 33,
      "sha256" => String.duplicate("ab", 32),
      "width" => 64,
      "height" => 32
    }

    result = %{
      "attachment_id" => @attachment,
      "document_id" => @document,
      "artifact_receipt" => forged_from_nothing
    }

    assert :ok =
             Broker.receive_envelope(
               Broker,
               c.host_id,
               response(c.generation, 3, "receipt-a-response", first, result)
             )

    assert_receive {:request_result, {:error, %{"code" => "malformed_message"}}}
    assert Artifacts.get(forged_from_nothing["artifact_ref"]) == nil

    second =
      begin_screenshot(
        Broker,
        c,
        "upload-receipt-b",
        "grant-receipt-b",
        1_000,
        "screenshot-receipt-b"
      )

    conn =
      upload_conn("upload-receipt-b", "grant-receipt-b", "image/png", png(64, 32), c.credential)

    assert %{"artifact_receipt" => issued} = json_response(conn, 200)

    tampered = %{issued | "receipt_id" => "forged-receipt-b"}
    result = %{result | "artifact_receipt" => tampered}

    assert :ok =
             Broker.receive_envelope(
               Broker,
               c.host_id,
               response(c.generation, 4, "receipt-b-response", second, result)
             )

    assert_receive {:request_result, {:error, %{"code" => "malformed_message"}}}

    events = Events.list_session(@session)

    completed_ids =
      events
      |> Enum.filter(&(&1.type == "browser.request.completed"))
      |> Enum.map(& &1.payload["request_id"])

    refute "screenshot-receipt-a" in completed_ids
    refute "screenshot-receipt-b" in completed_ids

    failed_ids =
      events
      |> Enum.filter(&(&1.type == "browser.request.failed"))
      |> Enum.map(& &1.payload["request_id"])

    assert "screenshot-receipt-a" in failed_ids
    assert "screenshot-receipt-b" in failed_ids
  end

  test "references-only invariant: no event on the spine carries artifact bytes" do
    :ok = Events.subscribe_firehose()
    c = connected_connection()

    request =
      begin_screenshot(
        Broker,
        c,
        "upload-invariant",
        "grant-invariant",
        1_000,
        "screenshot-invariant"
      )

    png = marked_png(64, 32)
    assert png =~ @marker

    conn = upload_conn("upload-invariant", "grant-invariant", "image/png", png, c.credential)
    assert %{"artifact_receipt" => receipt} = json_response(conn, 200)

    result = %{
      "attachment_id" => @attachment,
      "document_id" => @document,
      "artifact_receipt" => receipt
    }

    assert :ok =
             Broker.receive_envelope(
               Broker,
               c.host_id,
               response(c.generation, 3, "invariant-response", request, result)
             )

    assert_receive {:request_result, {:ok, _}}
    _ = :sys.get_state(Broker)

    get = fetch_conn(receipt["artifact_ref"], c.credential)
    assert get.status == 200
    assert get.resp_body == png

    artifact = Artifacts.get(receipt["artifact_ref"])
    assert artifact.bytes == png

    host_session = "browser-host:" <> c.host_id
    streamed = drain_events()
    relevant = Enum.filter(streamed, &(&1.session_id in [@session, host_session]))

    assert Enum.any?(relevant, &(&1.type == "browser.host.connected"))
    assert Enum.any?(relevant, &(&1.type == "browser.wire"))
    assert Enum.any?(relevant, &(&1.type == "browser.request.started"))
    assert Enum.any?(relevant, &(&1.type == "browser.request.completed"))

    assert %Event{} = stored = Enum.find(relevant, &(&1.type == "browser.artifact.stored"))
    assert stored.payload["artifact_receipt"]["sha256"] == artifact.sha256

    for event <- relevant do
      refute_leaks(event.payload, png)
    end

    persisted =
      inspect(Events.list_session(@session)) <> inspect(Events.list_session(host_session))

    refute persisted =~ @marker
    refute persisted =~ Base.encode64(png)
    refute persisted =~ Base.encode16(png, case: :lower)
  end

  test "retrieval authz: host credential fetches bytes, wrong or missing credential is rejected" do
    c = connected_connection()
    request = begin_screenshot(Broker, c, "upload-get", "grant-get", 1_000, "screenshot-get")

    png = marked_png(64, 32)
    conn = upload_conn("upload-get", "grant-get", "image/png", png, c.credential)
    assert %{"artifact_receipt" => receipt} = json_response(conn, 200)

    result = %{
      "attachment_id" => @attachment,
      "document_id" => @document,
      "artifact_receipt" => receipt
    }

    assert :ok =
             Broker.receive_envelope(
               Broker,
               c.host_id,
               response(c.generation, 3, "get-response", request, result)
             )

    assert_receive {:request_result, {:ok, _}}

    assert :ok = Operations.validate_exchange("browser_screenshot", request["params"], result)

    get = fetch_conn(receipt["artifact_ref"], c.credential)
    assert get.status == 200
    assert get.resp_body == png

    wrong = fetch_conn(receipt["artifact_ref"], "wrong-credential-entirely")
    assert %{"error" => %{"code" => "unavailable"}} = json_response(wrong, 403)

    anonymous = fetch_conn(receipt["artifact_ref"], nil)
    assert %{"error" => %{"code" => "unavailable"}} = json_response(anonymous, 403)

    missing = fetch_conn("browser-artifact-does-not-exist", c.credential)
    assert %{"error" => %{"code" => "unavailable"}} = json_response(missing, 403)
  end

  defp refute_leaks(payload, png) do
    dumped = inspect(payload)

    refute dumped =~ @marker, "event payload leaked raw artifact bytes: #{inspect(payload)}"
    refute dumped =~ Base.encode64(png), "event payload leaked base64 artifact bytes"
    refute dumped =~ Base.encode64(png, padding: false)
    refute dumped =~ Base.url_encode64(png)
    refute dumped =~ Base.url_encode64(png, padding: false)
    refute dumped =~ Base.encode16(png, case: :lower)
    refute dumped =~ Base.encode16(png, case: :upper)
  end

  defp drain_events do
    receive do
      {:stateagent_event, event} -> [event | drain_events()]
    after
      50 -> []
    end
  end

  defp fail_pending(server, c, request, sequence) do
    error = structured("malformed_message")

    assert :ok =
             Broker.receive_envelope(
               server,
               c.host_id,
               error_response(c.generation, sequence, "fail-pending-#{sequence}", request, error)
             )

    assert_receive {:request_result, {:error, %{"code" => "malformed_message"}}}
  end

  defp upload_conn(upload_id, grant_ref, media_type, bytes, credential) do
    conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("content-type", media_type)
      |> put_req_header("x-artifact-grant-ref", grant_ref)

    conn =
      if credential,
        do: put_req_header(conn, "authorization", "Bearer #{credential}"),
        else: conn

    put(conn, "/browser/artifacts/#{upload_id}", bytes)
  end

  defp fetch_conn(artifact_ref, credential) do
    conn = build_conn() |> put_req_header("accept", "application/json")

    conn =
      if credential,
        do: put_req_header(conn, "authorization", "Bearer #{credential}"),
        else: conn

    get(conn, "/browser/artifacts/#{artifact_ref}")
  end

  defp connected_connection(server \\ Broker) do
    c = paired_connection(server)
    attach!(server, c)

    on_exit(fn ->
      server_pid = if is_atom(server), do: Process.whereis(server), else: server

      if server_pid && Process.alive?(server_pid),
        do: _ = Broker.disconnect(server, c.host_id, c.generation)
    end)

    c
  end

  defp paired_connection(server) do
    {:ok, pairing} = Broker.issue_pairing(server)

    {:ok, connection} =
      Broker.connect(server, %{"pairing_code" => pairing.pairing_code}, self(), fixture!("hello"))

    connection
  end

  defp attach!(server, c) do
    assert :ok = Broker.receive_envelope(server, c.host_id, proposal(c.generation, 1))

    parent = self()

    supervised_request(
      fn ->
        Broker.request(
          server,
          @session,
          c.host_id,
          "browser_attach",
          %{"user_gesture" => true, "attach_proposal_id" => "proposal-integration"},
          request_id: "attach-integration"
        )
      end,
      parent
    )

    assert_receive {:browser_request, envelope}

    result = %{
      "attachment_id" => @attachment,
      "document_id" => @document,
      "attach_proposal_id" => "proposal-integration",
      "url" => "https://example.com/",
      "title" => "Example"
    }

    assert :ok =
             Broker.receive_envelope(
               server,
               c.host_id,
               response(c.generation, 2, "attach-integration-response", envelope["body"], result)
             )

    assert_receive {:request_result, {:ok, _}}
  end

  defp begin_screenshot(server, c, upload_id, grant_ref, max_bytes, request_id, deadline \\ nil) do
    parent = self()
    deadline = deadline || System.system_time(:millisecond) + 5_000
    expires_at = deadline |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    params = %{
      "attachment_id" => @attachment,
      "document_id" => @document,
      "artifact_upload" => %{
        "upload_id" => upload_id,
        "grant_ref" => grant_ref,
        "request_id" => request_id,
        "max_bytes" => max_bytes,
        "media_types" => ["image/png"],
        "expires_at" => expires_at,
        "deadline_ms" => deadline
      }
    }

    supervised_request(
      fn ->
        Broker.request(server, @session, c.host_id, "browser_screenshot", params,
          request_id: request_id,
          deadline_ms: deadline
        )
      end,
      parent
    )

    assert_receive {:browser_request, envelope}
    envelope["body"]
  end

  defp supervised_request(fun, parent) do
    start_supervised!(
      Task.child_spec(fn -> send(parent, {:request_result, fun.()}) end)
      |> Map.put(:id, {:request, System.unique_integer([:positive])})
    )
  end

  defp start_clock do
    key = System.unique_integer([:positive])
    :persistent_term.put(clock_key(key), System.system_time(:millisecond))
    on_exit(fn -> :persistent_term.erase(clock_key(key)) end)
    key
  end

  defp clock_key(key), do: {__MODULE__, :clock, key}
  defp now_ms(key), do: :persistent_term.get(clock_key(key))
  defp advance_clock!(key, ms), do: :persistent_term.put(clock_key(key), now_ms(key) + ms)

  defp start_broker(clock) do
    name = Module.concat(__MODULE__, "Broker#{System.unique_integer([:positive])}")
    start_supervised!({Broker, name: name, now: fn :millisecond -> now_ms(clock) end})
  end

  defp structured(code), do: %{"code" => code, "message" => code, "details" => %{}}

  defp marked_png(width, height, payload \\ @marker),
    do: png(width, height) <> <<byte_size(payload)::32, "IDAT">> <> payload <> <<0::32>>

  defp png(width, height),
    do:
      <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", width::32, height::32, 8, 6, 0, 0, 0,
        0::32>>

  defp proposal(generation, sequence),
    do:
      envelope("host_event", generation, sequence, "proposal-integration", %{
        "data" => %{
          "event" => "attach_proposed",
          "attach_proposal_id" => "proposal-integration",
          "url" => "https://example.com/",
          "title" => "Example"
        }
      })

  defp response(generation, sequence, id, request, result),
    do:
      envelope("response", generation, sequence, id, %{
        "request_id" => request["request_id"],
        "operation" => request["operation"],
        "result" => result
      })

  defp error_response(generation, sequence, id, request, error),
    do:
      envelope("response", generation, sequence, id, %{
        "request_id" => request["request_id"],
        "operation" => request["operation"],
        "error" => error
      })

  defp envelope(kind, generation, sequence, id, body),
    do: %{
      "protocol_version" => 1,
      "kind" => kind,
      "message_id" => id,
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => generation,
      "sequence" => sequence,
      "body" => body
    }

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
