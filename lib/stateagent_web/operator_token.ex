defmodule StateagentWeb.OperatorToken do
  @moduledoc """
  The Observatory access token used when no HTTP Basic credentials are
  configured (see `StateagentWeb.OperatorAuth`), in the style of Jupyter's
  login token.

  Source, in order:

    1. `config :stateagent, :observatory_token` — set from the
       `OBSERVATORY_TOKEN` environment variable in `config/runtime.exs`
       (and to a fixed value in `config/test.exs`).
    2. A token file next to the configured `Stateagent.Repo` database
       (`<database dir>/<database name>.observatory_token`). It is created on
       first use with 32 random bytes, url-safe Base64, mode `0600`, and
       reused across restarts. Delete it and restart to rotate the token.

  Sessions never carry the token itself: they carry `fingerprint/1`, an
  HMAC of the token keyed by the endpoint's `secret_key_base`. Rotating the
  token changes the fingerprint and so invalidates every session.
  """

  require Logger

  @file_suffix ".observatory_token"
  @token_bytes 32

  @doc "The current token. Generates and persists one if none exists."
  @spec current() :: binary()
  def current do
    case Application.get_env(:stateagent, :observatory_token) do
      token when is_binary(token) and token != "" -> token
      _other -> file_token()
    end
  end

  @doc "True when `given` equals the current token (constant-time over fingerprints)."
  @spec valid?(term()) :: boolean()
  def valid?(given) when is_binary(given) and given != "" do
    Plug.Crypto.secure_compare(fingerprint(given), fingerprint(current()))
  end

  def valid?(_given), do: false

  @doc "The session-safe fingerprint of `token`: never the token itself."
  @spec fingerprint(binary()) :: binary()
  def fingerprint(token) when is_binary(token) do
    secret = StateagentWeb.Endpoint.config(:secret_key_base)

    :hmac
    |> :crypto.mac(:sha256, secret, "stateagent-observatory-token:" <> token)
    |> Base.url_encode64(padding: false)
  end

  @doc "Where the generated token is persisted, beside the Repo database."
  @spec path() :: Path.t()
  def path do
    database =
      :stateagent
      |> Application.get_env(Stateagent.Repo, [])
      |> Keyword.fetch!(:database)
      |> Path.expand()

    Path.join(
      Path.dirname(database),
      Path.basename(database, Path.extname(database)) <> @file_suffix
    )
  end

  @doc """
  Reads the token persisted at `path`, or creates one there (mode `0600`).
  Safe against a concurrent creator: an existing file always wins.
  """
  @spec load_or_create(Path.t()) :: binary()
  def load_or_create(path) do
    case read(path) do
      {:ok, token} -> token
      :error -> create(path)
    end
  end

  @doc "The local URL that logs a browser in, e.g. `http://127.0.0.1:4000/observatory?token=…`."
  @spec login_url() :: binary()
  def login_url do
    http = StateagentWeb.Endpoint.config(:http) || []
    port = Keyword.get(http, :port, 4000)
    host = http |> Keyword.get(:ip, {127, 0, 0, 1}) |> local_host()

    "http://#{host}:#{port}/observatory?" <> URI.encode_query(%{"token" => current()})
  end

  @doc """
  Logs the login URL once at boot, when the endpoint serves HTTP and no
  Basic credentials are configured. Generating the token here also means the
  token file exists as soon as the server is up.
  """
  @spec announce() :: :ok
  def announce do
    if StateagentWeb.OperatorAuth.credentials() == nil and
         Phoenix.Endpoint.server?(:stateagent, StateagentWeb.Endpoint) do
      Logger.info("Observatory: " <> login_url())
    end

    :ok
  end

  defp file_token do
    path = path()
    key = {__MODULE__, path}

    case :persistent_term.get(key, nil) do
      nil ->
        token = load_or_create(path)
        :persistent_term.put(key, token)
        token

      token ->
        token
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> :error
          token -> {:ok, token}
        end

      {:error, _reason} ->
        :error
    end
  end

  defp create(path) do
    token = @token_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    File.mkdir_p!(Path.dirname(path))

    case File.open(path, [:write, :exclusive]) do
      {:ok, device} ->
        # Restrict before the secret is written, so it is never world-readable.
        File.chmod!(path, 0o600)
        IO.binwrite(device, token <> "\n")
        File.close(device)
        token

      {:error, :eexist} ->
        case read(path) do
          {:ok, existing} -> existing
          :error -> replace(path, token)
        end

      {:error, reason} ->
        raise File.Error, reason: reason, action: "create Observatory token file", path: path
    end
  end

  # An existing but empty file (e.g. truncated): overwrite it, keeping 0600.
  defp replace(path, token) do
    File.chmod!(path, 0o600)
    File.write!(path, token <> "\n")
    token
  end

  defp local_host({0, 0, 0, 0}), do: "127.0.0.1"
  defp local_host({0, 0, 0, 0, 0, 0, 0, 0}), do: "127.0.0.1"
  defp local_host({_a, _b, _c, _d} = ip), do: ip |> :inet.ntoa() |> to_string()
  defp local_host(ip) when is_tuple(ip), do: "[#{ip |> :inet.ntoa() |> to_string()}]"
  defp local_host(_other), do: "127.0.0.1"
end
