defmodule StateagentWeb.BrowserCors do
  @moduledoc """
  CORS for the browser-host artifact API.

  The Firefox host extension uploads PNG evidence from a moz-extension origin,
  so preflight (OPTIONS) and actual responses must carry CORS headers. The
  endpoint authenticates with a bearer credential, not cookies, so a wildcard
  origin leaks nothing.
  """

  import Plug.Conn

  @allow_headers "authorization, content-type, x-artifact-grant-ref, x-image-width, x-image-height"
  @allow_methods "GET, PUT, OPTIONS"

  def init(opts), do: opts

  def call(conn, _opts) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-headers", @allow_headers)
    |> put_resp_header("access-control-allow-methods", @allow_methods)
    |> maybe_preflight()
  end

  defp maybe_preflight(%{method: "OPTIONS"} = conn) do
    conn
    |> put_resp_header("access-control-max-age", "86400")
    |> send_resp(:no_content, "")
    |> halt()
  end

  defp maybe_preflight(conn), do: conn
end
