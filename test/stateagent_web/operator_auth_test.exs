defmodule StateagentWeb.OperatorAuthTest do
  use StateagentWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Plug.BasicAuth, only: [encode_basic_auth: 2]

  alias Stateagent.Events
  alias Stateagent.Test.ObservatoryCapabilityCatalog
  alias StateagentWeb.OperatorAuth
  alias StateagentWeb.OperatorToken

  @session_key "stateagent_operator"

  setup do
    previous_auth = Application.get_env(:stateagent, :observatory_auth)
    previous_token = Application.get_env(:stateagent, :observatory_token)
    previous_loader = Application.get_env(:stateagent, :observatory_capability_loader)

    on_exit(fn ->
      restore_env(:observatory_auth, previous_auth)
      restore_env(:observatory_token, previous_token)
      restore_env(:observatory_capability_loader, previous_loader)
    end)

    Application.put_env(:stateagent, :observatory_capability_loader, ObservatoryCapabilityCatalog)

    Application.delete_env(:stateagent, :observatory_auth)
    :ok
  end

  @token "test-observatory-token"

  defp last_auth_event do
    "observatory"
    |> Events.list_session()
    |> Enum.filter(&(&1.type == "auth.check"))
    |> List.last()
  end

  describe "token mode (no Basic credentials)" do
    test "denies a loopback request without a token", %{conn: conn} do
      conn = get(conn, ~p"/observatory")

      assert conn.remote_ip == {127, 0, 0, 1}
      assert conn.status == 401
      assert conn.halted
      refute conn.assigns[:current_operator]
      assert conn.resp_body =~ "observatory?token="
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ "Bearer"

      event = last_auth_event()
      assert event.payload["result"] == "denied"
      assert event.payload["reason"] == "missing_token"
      assert event.payload["remote_ip"] == "127.0.0.1"
    end

    test "denies a proxied (forwarded-header) loopback request without a token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("x-forwarded-for", "203.0.113.9")
        |> put_req_header("x-forwarded-proto", "https")
        |> put_req_header("forwarded", "for=203.0.113.9;proto=https")
        |> get(~p"/observatory")

      assert conn.status == 401
      assert last_auth_event().payload["reason"] == "missing_token"
    end

    test "denies a remote request without a token", %{conn: conn} do
      conn =
        conn
        |> Map.replace!(:remote_ip, {192, 168, 1, 50})
        |> get(~p"/observatory")

      assert conn.status == 401
      assert last_auth_event().payload["remote_ip"] == "192.168.1.50"
    end

    test "a query token stamps the session, redirects without it, and the session works", %{
      conn: conn
    } do
      conn = get(conn, "/observatory/firehose?token=#{@token}&filter=x")

      assert conn.status == 302
      assert [location] = get_resp_header(conn, "location")
      assert location == "/observatory/firehose?filter=x"
      refute location =~ @token

      session = get_session(conn)
      assert session[@session_key] == "local"
      refute Enum.any?(Map.values(session), &(is_binary(&1) and &1 =~ @token))

      followed = conn |> recycle() |> get(~p"/observatory")
      assert followed.status == 200
      assert followed.assigns[:current_operator] == "local"

      assert {:ok, _view, _html} = live(recycle(followed), ~p"/observatory")
    end

    test "a query token alone redirects to the bare path", %{conn: conn} do
      conn = get(conn, "/observatory?token=#{@token}")
      assert redirected_to(conn, 302) == "/observatory"
    end

    test "a bearer token is admitted", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> @token)
        |> get(~p"/observatory")

      assert conn.status == 200
      assert conn.assigns[:current_operator] == "local"
      refute last_auth_event()
    end

    test "a wrong query token is denied", %{conn: conn} do
      conn = get(conn, "/observatory?token=wrong")

      assert conn.status == 401
      assert last_auth_event().payload["reason"] == "invalid_token"
    end

    test "a wrong bearer token is denied", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer wrong")
        |> get(~p"/observatory")

      assert conn.status == 401
      assert last_auth_event().payload["reason"] == "invalid_token"
    end

    test "a wrong query token is denied even with a valid session", %{conn: conn} do
      conn = conn |> log_in_operator() |> get("/observatory?token=wrong")

      assert conn.status == 401
    end

    test "a Basic header is not a token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", encode_basic_auth("operator", "hunter2"))
        |> get(~p"/observatory")

      assert conn.status == 401
    end

    test "a session stamped with only an identity (no token fingerprint) is denied", %{
      conn: conn
    } do
      conn =
        conn
        |> init_test_session(%{@session_key => "local"})
        |> get(~p"/observatory")

      assert conn.status == 401
    end

    test "rotating the token invalidates existing sessions", %{conn: conn} do
      conn = get(conn, "/observatory?token=#{@token}")
      assert conn.status == 302
      session = get_session(conn)

      Application.put_env(:stateagent, :observatory_token, "rotated-token")

      stale = conn |> recycle() |> get(~p"/observatory")
      assert stale.status == 401
      assert last_auth_event().payload["reason"] == "stale_token"
      refute get_session(stale)[@session_key]

      socket = %Phoenix.LiveView.Socket{}
      assert {:halt, _socket} = OperatorAuth.on_mount(:ensure_authenticated, %{}, session, socket)

      fresh = build_conn() |> get("/observatory?token=rotated-token")
      assert fresh.status == 302
      assert fresh |> recycle() |> get(~p"/observatory") |> Map.fetch!(:status) == 200
    end

    test "treats a malformed Basic config as unconfigured (token mode)", %{conn: conn} do
      Application.put_env(:stateagent, :observatory_auth, username: "lonely")

      assert get(conn, ~p"/observatory").status == 401
      assert conn |> log_in_operator() |> get(~p"/observatory") |> Map.fetch!(:status) == 200
    end
  end

  describe "/dev routes" do
    test "deny requests without a token", %{conn: conn} do
      for path <- ["/dev/dashboard/home", "/dev/mailbox"] do
        assert get(conn, path).status == 401
      end
    end

    test "admit a logged-in operator", %{conn: conn} do
      conn = log_in_operator(conn)

      assert {:ok, _view, _html} = live(conn, "/dev/dashboard/home")
      assert get(conn, "/dev/mailbox").status == 200
    end
  end

  describe "with configured credentials" do
    setup do
      Application.put_env(:stateagent, :observatory_auth,
        username: "operator",
        password: "hunter2"
      )

      :ok
    end

    test "rejects requests without credentials", %{conn: conn} do
      conn = get(conn, ~p"/observatory")

      assert conn.status == 401
      assert conn.halted
      refute conn.assigns[:current_operator]
    end

    test "rejects wrong credentials with constant-time comparison", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", encode_basic_auth("operator", "wrong"))
        |> get(~p"/observatory")

      assert conn.status == 401

      event = List.last(Events.list_session("observatory"))
      assert event.type == "auth.check"
      assert event.payload["result"] == "denied"
      assert event.payload["reason"] == "invalid_credentials"
    end

    test "admits correct credentials and stamps the verified identity", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", encode_basic_auth("operator", "hunter2"))
        |> get(~p"/observatory")

      assert conn.status == 200
      assert conn.assigns[:current_operator] == "operator"
      assert get_session(conn)[@session_key] == "operator"

      refute Enum.any?(Events.list_session("observatory"), &(&1.type == "auth.check"))
    end

    test "ignores the Observatory token", %{conn: conn} do
      assert get(conn, "/observatory?token=#{@token}").status == 401

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> @token)
        |> get(~p"/observatory")

      assert conn.status == 401
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ "Basic"
    end

    test "the authenticated page mounts with the operator identity", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", encode_basic_auth("operator", "hunter2"))

      {:ok, _view, _html} = live(conn, ~p"/observatory")
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:stateagent, key)
  defp restore_env(key, value), do: Application.put_env(:stateagent, key, value)

  describe "on_mount :ensure_authenticated" do
    test "continues with the stamped operator identity and current token fingerprint" do
      socket = %Phoenix.LiveView.Socket{}
      fingerprint = OperatorToken.fingerprint(@token)

      assert {:cont, socket} =
               OperatorAuth.on_mount(
                 :ensure_authenticated,
                 %{},
                 %{@session_key => "local", "stateagent_operator_token" => fingerprint},
                 socket
               )

      assert socket.assigns.current_operator == "local"
    end

    test "halts a token-mode mount whose session lacks the token fingerprint" do
      socket = %Phoenix.LiveView.Socket{}

      assert {:halt, _socket} =
               OperatorAuth.on_mount(
                 :ensure_authenticated,
                 %{},
                 %{@session_key => "local"},
                 socket
               )
    end

    test "with Basic credentials, halts a session with only an identity" do
      Application.put_env(:stateagent, :observatory_auth, username: "operator", password: "x")
      session = %{@session_key => "operator"}

      assert {:halt, _socket} =
               OperatorAuth.on_mount(
                 :ensure_authenticated,
                 %{},
                 session,
                 %Phoenix.LiveView.Socket{}
               )
    end

    test "with Basic credentials, continues until the password changes" do
      Application.put_env(:stateagent, :observatory_auth, username: "operator", password: "x")
      socket = %Phoenix.LiveView.Socket{}

      session = %{
        @session_key => "operator",
        "stateagent_operator_token" => OperatorAuth.credential_fingerprint()
      }

      assert {:cont, socket} =
               OperatorAuth.on_mount(
                 :ensure_authenticated,
                 %{},
                 session,
                 socket
               )

      assert socket.assigns.current_operator == "operator"

      Application.put_env(:stateagent, :observatory_auth, username: "operator", password: "y")

      assert {:halt, _socket} =
               OperatorAuth.on_mount(
                 :ensure_authenticated,
                 %{},
                 session,
                 %Phoenix.LiveView.Socket{}
               )
    end

    test "halts a mount whose session lacks the plug stamp" do
      socket = %Phoenix.LiveView.Socket{}

      assert {:halt, socket} = OperatorAuth.on_mount(:ensure_authenticated, %{}, %{}, socket)

      assert {:redirect, %{to: "/"}} = socket.redirected
    end
  end
end
