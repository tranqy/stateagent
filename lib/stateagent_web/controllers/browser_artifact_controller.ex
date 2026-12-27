defmodule StateagentWeb.BrowserArtifactController do
  use StateagentWeb, :controller

  alias Stateagent.Browser.Broker

  def preflight(conn, _params), do: send_resp(conn, :no_content, "")

  def create(conn, %{"upload_id" => upload_id}) do
    with {:ok, credential} <- bearer(conn),
         [grant_ref] <- get_req_header(conn, "x-artifact-grant-ref"),
         {:ok, authorization} <- Broker.authorize_artifact(credential, upload_id, grant_ref),
         {:ok, body, conn} <- read_bounded(conn, authorization.max_bytes),
         {:ok, receipt} <-
           Broker.store_artifact(
             authorization.reservation_id,
             upload_id,
             content_type(conn),
             body
           ) do
      json(conn, %{"artifact_receipt" => receipt})
    else
      {:error, %{"code" => code} = error} ->
        conn |> put_status(status(code)) |> json(%{"error" => error})

      _ ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => %{"code" => "malformed_message"}})
    end
  end

  def show(conn, %{"artifact_ref" => artifact_ref}) do
    with {:ok, credential} <- bearer(conn),
         {:ok, artifact} <- Broker.fetch_artifact(credential, artifact_ref) do
      conn
      |> put_resp_content_type(artifact.media_type)
      |> put_resp_header("cache-control", "private, immutable")
      |> put_resp_header("content-disposition", ~s(inline; filename="#{artifact.artifact_ref}"))
      |> send_resp(200, artifact.bytes)
    else
      {:error, %{"code" => code} = error} ->
        conn |> put_status(status(code)) |> json(%{"error" => error})
    end
  end

  defp read_bounded(conn, max_bytes) do
    case Plug.Conn.read_body(conn,
           length: max_bytes + 1,
           read_length: min(max_bytes + 1, 1_000_000)
         ) do
      {:ok, body, conn} when byte_size(body) <= max_bytes -> {:ok, body, conn}
      _ -> {:error, %{"code" => "artifact_too_large"}}
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> credential] when credential != "" -> {:ok, credential}
      _ -> {:error, %{"code" => "unavailable"}}
    end
  end

  defp content_type(conn), do: conn |> get_req_header("content-type") |> List.first()
  defp status("artifact_too_large"), do: 413
  defp status("malformed_message"), do: :bad_request
  defp status("timed_out"), do: :request_timeout
  defp status(_), do: :forbidden
end
