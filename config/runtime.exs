import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

unless config_env() == :test do
  api_key = System.get_env("FIREWORKS_API_KEY")

  api_key =
    if is_binary(api_key) and String.trim(api_key) != "" do
      api_key
    else
      if config_env() == :prod do
        raise "FIREWORKS_API_KEY is missing or blank"
      end

      require Logger
      Logger.warning("FIREWORKS_API_KEY is not configured; LLM sessions will fail")
      nil
    end

  if api_key do
    config :stateagent, :llm, api_key: api_key
  end

  # The seam judge (a decision model) is off unless enabled in
  # config or per session; this only supplies its bearer token.
  seam_judge_key = System.get_env("SEAM_JUDGE_API_KEY")

  if is_binary(seam_judge_key) and String.trim(seam_judge_key) != "" do
    config :stateagent, :seam_judge, api_key: seam_judge_key
  end
end

# Observatory authentication. When both OBSERVATORY_USERNAME and
# OBSERVATORY_PASSWORD are set, every Observatory request requires HTTP
# Basic auth with those credentials. Without them every request needs the
# Observatory token (StateagentWeb.OperatorToken): OBSERVATORY_TOKEN if set,
# otherwise one generated on first boot and kept next to the database. The
# login URL is logged at boot. Loopback requests are not exempt, because a
# same-host proxy makes every remote request look like loopback. Setting exactly one of the two variables is a
# misconfiguration and fails closed (raise in prod, warning otherwise).
# Computed at the top level so the prod bind below can reference it.
observatory_auth =
  if config_env() == :test do
    nil
  else
    raw_observatory_username = System.get_env("OBSERVATORY_USERNAME")
    raw_observatory_password = System.get_env("OBSERVATORY_PASSWORD")

    observatory_username =
      if is_binary(raw_observatory_username) and String.trim(raw_observatory_username) != "",
        do: String.trim(raw_observatory_username)

    observatory_password =
      if is_binary(raw_observatory_password) and String.trim(raw_observatory_password) != "",
        do: String.trim(raw_observatory_password)

    case {observatory_username, observatory_password} do
      {nil, nil} ->
        nil

      {username, password} when username != nil and password != nil ->
        [username: username, password: password]

      {_username, _password} ->
        if config_env() == :prod do
          raise "OBSERVATORY_USERNAME and OBSERVATORY_PASSWORD must be configured together"
        end

        require Logger
        Logger.warning("Set both OBSERVATORY_USERNAME and OBSERVATORY_PASSWORD to enable auth")

        nil
    end
  end

if observatory_auth do
  config :stateagent, :observatory_auth, observatory_auth
end

unless config_env() == :test do
  observatory_token = System.get_env("OBSERVATORY_TOKEN")

  if is_binary(observatory_token) and String.trim(observatory_token) != "" do
    config :stateagent, :observatory_token, String.trim(observatory_token)
  end
end

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/stateagent start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :stateagent, StateagentWeb.Endpoint, server: true
end

config :stateagent, StateagentWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :prod do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /etc/stateagent/stateagent.db
      """

  config :stateagent, Stateagent.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :stateagent, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  # Safe bind default: loopback unless Observatory authentication is
  # explicitly configured. With auth configured the operator has opted in
  # to exposing the control plane, so bind on all interfaces as before.
  # (StateagentWeb.OperatorAuth still denies unauthenticated requests.)
  bind_ip =
    if observatory_auth,
      do: {0, 0, 0, 0, 0, 0, 0, 0},
      else: {127, 0, 0, 1}

  config :stateagent, StateagentWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Bind to loopback by default; see bind_ip above. Set to
      # {0, 0, 0, 0, 0, 0, 0, 0} (all interfaces) only with auth configured.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: bind_ip
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :stateagent, StateagentWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :stateagent, StateagentWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :stateagent, Stateagent.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://swoosh.hexdocs.pm/Swoosh.html#module-installation for details.
end
