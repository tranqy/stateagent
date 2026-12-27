defmodule StateagentWeb.BrowserSocketTest do
  @moduledoc "Upgrade requests sent through the endpoint, with production's origin settings."

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias StateagentWeb.Endpoint

  setup do
    config = Application.fetch_env!(:stateagent, Endpoint)

    # As in config/runtime.exs. Production leaves `check_origin` unset, which
    # Phoenix treats as `true`.
    production =
      Keyword.merge(config,
        url: [host: "agent.example", port: 443, scheme: "https"],
        check_origin: true
      )

    Endpoint.config_change(%{Endpoint => production}, [])
    on_exit(fn -> Endpoint.config_change(%{Endpoint => config}, []) end)
  end

  test "the extension may connect" do
    assert upgrade("moz-extension://6f1c1a52-6d0c-4b0e-9a55-0d8f3f5f0c11").state == :upgraded
  end

  test "a client that sends no origin may connect" do
    assert upgrade(nil).state == :upgraded
  end

  test "web pages may not connect" do
    capture_log(fn ->
      for origin <- ["https://agent.example", "https://evil.example", "http://localhost", "null"] do
        assert %{status: 403, state: :sent} = upgrade(origin)
      end
    end)
  end

  test "frames are limited to about one protocol envelope" do
    conn = upgrade(nil)
    assert [websocket: {_handler, _state, opts}] = sent_upgrades(conn)
    assert opts[:max_frame_size] in 262_144..300_000
  end

  defp upgrade(origin) do
    conn =
      %{
        conn(:get, "/browser/socket/websocket?vsn=2.0.0")
        | host: "agent.example",
          req_headers: [{"host", "agent.example"}]
      }
      |> put_req_header("connection", "upgrade")
      |> put_req_header("upgrade", "websocket")
      |> put_req_header("sec-websocket-key", Base.encode64("0123456789abcdef"))
      |> put_req_header("sec-websocket-version", "13")

    conn = if origin, do: put_req_header(conn, "origin", origin), else: conn
    Endpoint.call(conn, [])
  end
end
