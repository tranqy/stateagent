defmodule StateagentWeb.BrowserArtifactControllerTest do
  use StateagentWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Stateagent.Browser.Broker
  alias Stateagent.Repo

  setup do
    connection = paired_connection()
    attach!(connection)
    on_exit(fn -> _ = Broker.disconnect(connection.host_id, connection.generation) end)
    %{connection: connection}
  end

  test "artifact preflight answers OPTIONS with permissive CORS headers", %{
    connection: _connection
  } do
    conn =
      build_conn()
      |> put_req_header("origin", "moz-extension://probe")
      |> put_req_header("access-control-request-method", "PUT")
      |> options("/browser/artifacts/upload-preflight")

    assert conn.status == 204
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]

    assert get_resp_header(conn, "access-control-allow-headers") == [
             "authorization, content-type, x-artifact-grant-ref, x-image-width, x-image-height"
           ]

    assert get_resp_header(conn, "access-control-allow-methods") == ["GET, PUT, OPTIONS"]
  end

  test "upload persists immutable bytes, rejects reuse, and GET obeys revocation", %{
    conn: conn,
    connection: c
  } do
    request = begin_screenshot(c, "upload-controller-1", "grant-controller-1", 1_000)
    png = png(64, 32)
    conn = upload(conn, c, "upload-controller-1", "grant-controller-1", "image/png", png)
    assert %{"artifact_receipt" => receipt} = json_response(conn, 200)
    assert {receipt["width"], receipt["height"]} == {64, 32}

    replay =
      Phoenix.ConnTest.build_conn()
      |> upload(c, "upload-controller-1", "grant-controller-1", "image/png", png)

    assert %{"error" => %{"code" => "stale"}} = json_response(replay, 403)

    result = %{
      "attachment_id" => "attachment-controller",
      "document_id" => "document-controller",
      "artifact_receipt" => receipt
    }

    assert :ok =
             Broker.receive_envelope(
               c.host_id,
               response(c.generation, 3, "screenshot-response", request, result)
             )

    assert_receive {:request_result, {:ok, _}}

    get_conn =
      Phoenix.ConnTest.build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{c.credential}")
      |> get("/browser/artifacts/#{receipt["artifact_ref"]}")

    assert get_conn.status == 200 and get_conn.resp_body == png
    assert :ok = Broker.revoke(c.host_id)

    revoked =
      Phoenix.ConnTest.build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{c.credential}")
      |> get("/browser/artifacts/#{receipt["artifact_ref"]}")

    assert %{"error" => %{"code" => "unavailable"}} = json_response(revoked, 403)
  end

  test "a database error while storing or reading does not crash the broker", %{
    conn: conn,
    connection: c
  } do
    broker = Process.whereis(Broker)
    _ = begin_screenshot(c, "upload-db", "grant-db", 1_000)

    Repo.query!("""
    CREATE TRIGGER refuse_artifacts BEFORE INSERT ON browser_artifacts
    BEGIN SELECT RAISE(ABORT, 'injected'); END
    """)

    log =
      capture_log(fn ->
        stored = upload(conn, c, "upload-db", "grant-db", "image/png", png(64, 32))
        assert %{"error" => %{"code" => "unavailable"}} = json_response(stored, 403)

        Repo.query!("ALTER TABLE browser_artifacts RENAME TO unreadable_artifacts")

        read =
          Phoenix.ConnTest.build_conn()
          |> put_req_header("authorization", "Bearer #{c.credential}")
          |> get("/browser/artifacts/artifact-1")

        assert %{"error" => %{"code" => "unavailable"}} = json_response(read, 403)
      end)

    assert log =~ "browser broker database error"
    assert Process.whereis(Broker) == broker
    assert {:ok, %{connected: true}} = Broker.status(c.host_id)
  end

  test "grant-specific cap rejects oversized bytes", %{conn: conn, connection: c} do
    _ = begin_screenshot(c, "upload-cap", "grant-cap", 32)
    conn = upload(conn, c, "upload-cap", "grant-cap", "image/png", png(64, 32))
    assert %{"error" => %{"code" => "artifact_too_large"}} = json_response(conn, 413)
  end

  test "server-derived type rejects spoofed MIME", %{conn: conn, connection: c} do
    _ = begin_screenshot(c, "upload-mime", "grant-mime", 1_000)
    conn = upload(conn, c, "upload-mime", "grant-mime", "image/jpeg", png(64, 32))
    assert %{"error" => %{"code" => "malformed_message"}} = json_response(conn, 400)
  end

  test "invalid bearer is rejected without credential leakage", %{conn: conn} do
    sentinel = "CONTROLLER-CREDENTIAL-SENTINEL"

    conn =
      conn
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{sentinel}")
      |> put_req_header("content-type", "image/png")
      |> put_req_header("x-artifact-grant-ref", "grant-unknown")
      |> put("/browser/artifacts/upload-unknown", "not-an-image")

    assert %{"error" => %{"code" => "unavailable"}} = response = json_response(conn, 403)
    refute inspect(response) =~ sentinel
    refute inspect(Stateagent.Events.list_session("browser-host:rejected")) =~ sentinel
  end

  defp begin_screenshot(c, upload_id, grant_ref, max_bytes) do
    parent = self()
    deadline = System.system_time(:millisecond) + 5_000
    request_id = "request-#{upload_id}"
    expires_at = deadline |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    params = %{
      "attachment_id" => "attachment-controller",
      "document_id" => "document-controller",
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
        Broker.request(Broker, "session-controller", c.host_id, "browser_screenshot", params,
          request_id: request_id,
          deadline_ms: deadline
        )
      end,
      parent
    )

    assert_receive {:browser_request, envelope}
    envelope["body"]
  end

  defp upload(conn, c, upload_id, grant_ref, type, bytes) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{c.credential}")
    |> put_req_header("content-type", type)
    |> put_req_header("x-artifact-grant-ref", grant_ref)
    |> put("/browser/artifacts/#{upload_id}", bytes)
  end

  defp paired_connection do
    {:ok, pairing} = Broker.issue_pairing()

    {:ok, connection} =
      Broker.connect(%{"pairing_code" => pairing.pairing_code}, self(), fixture!("hello"))

    connection
  end

  defp attach!(c) do
    assert :ok = Broker.receive_envelope(c.host_id, proposal(c.generation, 1))
    parent = self()

    supervised_request(
      fn ->
        Broker.request(
          Broker,
          "session-controller",
          c.host_id,
          "browser_attach",
          %{"user_gesture" => true, "attach_proposal_id" => "proposal-controller"},
          request_id: "attach-controller"
        )
      end,
      parent
    )

    assert_receive {:browser_request, envelope}

    result = %{
      "attachment_id" => "attachment-controller",
      "document_id" => "document-controller",
      "attach_proposal_id" => "proposal-controller",
      "url" => "https://example.com/",
      "title" => "Example"
    }

    assert :ok =
             Broker.receive_envelope(
               c.host_id,
               response(c.generation, 2, "attach-response", envelope["body"], result)
             )

    assert_receive {:request_result, {:ok, _}}
  end

  defp supervised_request(fun, parent) do
    start_supervised!(
      Task.child_spec(fn -> send(parent, {:request_result, fun.()}) end)
      |> Map.put(:id, {:request, System.unique_integer([:positive])})
    )
  end

  defp proposal(generation, sequence),
    do:
      envelope("host_event", generation, sequence, "proposal-message", %{
        "data" => %{
          "event" => "attach_proposed",
          "attach_proposal_id" => "proposal-controller",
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

  defp png(width, height),
    do:
      <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", width::32, height::32, 8, 6, 0, 0, 0,
        0::32>>

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
