defmodule StateagentWeb.OperatorAuth do
  @moduledoc """
  Authentication for the Observatory: the whole surface is the operator's
  control plane (it can start sessions, approve tool calls, and browse
  arbitrary directories), so every route behind it must prove an operator.

  Two enforcement layers, from the outside in:

    * `StateagentWeb.Plugs`-style HTTP plug (`plug StateagentWeb.OperatorAuth`)
      — guards every HTTP request. When `:observatory_auth` credentials are
      configured it requires HTTP Basic auth (`Plug.BasicAuth`, constant-time
      comparison). Without configured credentials it requires the
      Observatory token (`StateagentWeb.OperatorToken`), Jupyter-style:
      `?token=<token>` once in a browser (stamped into the signed session,
      then redirected away so the token leaves the address bar), or an
      `Authorization: Bearer <token>` header for local tools. There is no
      loopback exemption: a same-host reverse proxy (tailscale serve, nginx,
      ngrok, socat) makes every remote request look like `127.0.0.1`, so the
      client address proves nothing.

    * `on_mount: {StateagentWeb.OperatorAuth, :ensure_authenticated}` —
      declared on the `:observatory` `live_session` so no LiveView can mount
      from a socket that did not pass the HTTP plug: the plug stamps the
      signed session with the verified operator identity, and the hook
      rejects any mount whose session lacks it. The session also carries a
      fingerprint of the credential that admitted it (the token, or the
      Basic username and password), and is accepted only while that matches
      the current credential. So rotating the credential logs every session
      out, and knowing `secret_key_base` (public in `config/dev.exs`) is not
      enough to forge a session.

  The verified identity is stored in the signed session under
  `@session_key` and surfaces to LiveViews as the `:current_operator`
  assign — the server-verified principal that operator-intent surfaces
  (such as the permission-mode acknowledgement in `SessionsLive`) bind to.

  Every denial is observable: it emits an `auth.check` event on the event
  spine (session id `"observatory"`) — never an ad-hoc `Logger` call — so
  probes and misconfigurations show up in the firehose like everything else.
  Successful requests are not emitted: page loads would flood the log with
  noise, while denials are the security-relevant signal.
  """

  @behaviour Plug

  import Plug.Conn,
    only: [
      assign: 3,
      delete_session: 2,
      fetch_query_params: 1,
      get_req_header: 2,
      get_session: 2,
      halt: 1,
      put_resp_content_type: 2,
      put_resp_header: 3,
      put_session: 3,
      send_resp: 3
    ]

  import Phoenix.LiveView, only: [redirect: 2]

  alias Stateagent.Events
  alias StateagentWeb.OperatorToken

  @session_key "stateagent_operator"
  @fingerprint_session_key "stateagent_operator_token"
  @local_operator "local"
  @event_session "observatory"
  @realm "Stateagent Observatory"
  @token_denial_message """
  Stateagent Observatory: login required.

  Open the login link the server logged at boot
  ("Observatory: http://127.0.0.1:PORT/observatory?token=..."; scripts/server
  start prints it too), or send "Authorization: Bearer <token>". The token is
  OBSERVATORY_TOKEN if set, otherwise the .observatory_token file next to the
  database.
  """

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case credentials() do
      {_username, _password} -> verify_basic_auth(conn)
      nil -> verify_token(conn)
    end
  end

  @doc """
  LiveView `on_mount` guard for the authenticated `live_session`.

  Continues only when the signed session carries an operator identity
  stamped by the HTTP plug and the current credential's fingerprint;
  otherwise halts the mount with a redirect.
  """
  def on_mount(:ensure_authenticated, _params, session, socket) do
    case authenticated_identity(session) do
      {:ok, identity} ->
        {:cont, Phoenix.Component.assign(socket, :current_operator, identity)}

      :error ->
        {:halt, redirect(socket, to: "/")}
    end
  end

  @doc "The operator identity carried by a plug-stamped session, if any."
  @spec operator_identity(%{optional(binary()) => term()}) :: {:ok, binary()} | :error
  def operator_identity(session) when is_map(session) do
    case Map.get(session, @session_key) do
      identity when is_binary(identity) and identity != "" -> {:ok, identity}
      _other -> :error
    end
  end

  @doc """
  The operator identity of a session that is still valid: one stamped with
  the fingerprint of the current credential (Basic credentials when
  configured, the Observatory token otherwise).
  """
  @spec authenticated_identity(%{optional(binary()) => term()}) :: {:ok, binary()} | :error
  def authenticated_identity(session) when is_map(session) do
    with {:ok, identity} <- operator_identity(session),
         given when is_binary(given) <- session[@fingerprint_session_key],
         true <- Plug.Crypto.secure_compare(given, credential_fingerprint()) do
      {:ok, identity}
    else
      _other -> :error
    end
  end

  @doc "The session-safe fingerprint of the credential currently in force."
  @spec credential_fingerprint() :: binary()
  def credential_fingerprint do
    case credentials() do
      {username, password} -> OperatorToken.fingerprint("basic\0#{username}\0#{password}")
      nil -> OperatorToken.fingerprint(OperatorToken.current())
    end
  end

  @doc "The configured `:observatory_auth` credentials, or nil when absent."
  @spec credentials() :: {binary(), binary()} | nil
  def credentials do
    case Application.get_env(:stateagent, :observatory_auth) do
      [username: username, password: password]
      when is_binary(username) and is_binary(password) and username != "" and password != "" ->
        {username, password}

      _other ->
        nil
    end
  end

  defp verify_basic_auth(conn) do
    {username, password} = credentials()

    with {given_username, given_password} <- Plug.BasicAuth.parse_basic_auth(conn),
         true <-
           Plug.Crypto.secure_compare(given_username, username) and
             Plug.Crypto.secure_compare(given_password, password) do
      admit(conn, username)
    else
      _other -> deny(conn, :invalid_credentials)
    end
  end

  # Token mode. A `?token=` param or a Bearer header is checked first, so a
  # wrong token is denied even if the session is still valid.
  defp verify_token(conn) do
    conn = fetch_query_params(conn)

    case {conn.query_params["token"], bearer_token(conn)} do
      {token, _bearer} when is_binary(token) ->
        if OperatorToken.valid?(token),
          do: conn |> admit(@local_operator) |> redirect_without_token(),
          else: deny(conn, :invalid_token)

      {nil, bearer} when is_binary(bearer) ->
        if OperatorToken.valid?(bearer),
          do: admit(conn, @local_operator),
          else: deny(conn, :invalid_token)

      {nil, nil} ->
        verify_token_session(conn)

      _other ->
        deny(conn, :invalid_token)
    end
  end

  defp verify_token_session(conn) do
    session = %{
      @session_key => get_session(conn, @session_key),
      @fingerprint_session_key => get_session(conn, @fingerprint_session_key)
    }

    case {authenticated_identity(session), session[@fingerprint_session_key]} do
      {{:ok, identity}, _fingerprint} -> assign(conn, :current_operator, identity)
      {:error, nil} -> deny(conn, :missing_token)
      {:error, _stale} -> conn |> clear_operator_session() |> deny(:stale_token)
    end
  end

  defp bearer_token(conn) do
    Enum.find_value(get_req_header(conn, "authorization"), fn header ->
      case String.split(header, " ", parts: 2) do
        [scheme, token] -> if String.downcase(scheme) == "bearer", do: String.trim(token)
        _other -> nil
      end
    end)
  end

  # Keep the token out of the address bar, history and Referer headers.
  defp redirect_without_token(conn) do
    query =
      conn.query_string
      |> URI.query_decoder()
      |> Enum.reject(fn {key, _value} -> key == "token" end)
      |> URI.encode_query()

    location = if query == "", do: conn.request_path, else: conn.request_path <> "?" <> query

    conn
    |> put_resp_header("location", location)
    |> put_resp_content_type("text/plain")
    |> send_resp(302, "Logged in. Continue to #{location}\n")
    |> halt()
  end

  defp clear_operator_session(conn) do
    conn
    |> delete_session(@session_key)
    |> delete_session(@fingerprint_session_key)
  end

  defp admit(conn, identity) do
    conn
    |> assign(:current_operator, identity)
    |> put_session(@session_key, identity)
    |> put_session(@fingerprint_session_key, credential_fingerprint())
  end

  defp deny(conn, :invalid_credentials = reason) do
    emit_denial(conn, reason)

    conn
    |> Plug.BasicAuth.request_basic_auth(realm: @realm)
    |> halt()
  end

  defp deny(conn, reason) do
    emit_denial(conn, reason)

    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="#{@realm}"))
    |> put_resp_content_type("text/plain")
    |> send_resp(401, @token_denial_message)
    |> halt()
  end

  defp emit_denial(conn, reason) do
    payload = %{
      "schema_version" => 1,
      "result" => "denied",
      "reason" => to_string(reason),
      "request_path" => conn.request_path,
      "remote_ip" => conn.remote_ip |> :inet.ntoa() |> to_string()
    }

    case Events.emit(@event_session, "auth.check", payload) do
      {:ok, _event} -> :ok
      {:error, _changeset} -> :ok
    end
  rescue
    _exception -> :ok
  end
end
