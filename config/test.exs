import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :stateagent, Stateagent.Repo,
  database: Path.expand("../stateagent_test.db", __DIR__),
  # SQLite has one writer. Keeping one sandbox connection prevents the next
  # test owner from racing the previous owner's rollback during teardown. Async
  # database tests queue here while unrelated ExUnit cases remain parallel.
  pool_size: 1,
  queue_target: 5_000,
  queue_interval: 5_000,
  pool: Ecto.Adapters.SQL.Sandbox

# Route all LLM API requests through a Req.Test stub — tests never touch
# the network. Stub with Req.Test.stub(Stateagent.LLM.ChatCompletions, fun).
config :stateagent, :llm,
  api_key: "test-api-key",
  plug: {Req.Test, Stateagent.LLM.ChatCompletions}

# The seam judge (decision model) stays off and, if a test turns it on
# without a fake client, still never leaves the box.
config :stateagent, :seam_judge,
  enabled: false,
  plug: {Req.Test, Stateagent.LLM.SystemOne}

# Persist every event synchronously in tests (no TokenBuffer round-trip), so
# assertions on the event log see rows immediately. The batched path is
# covered by Stateagent.Events.TokenBuffer's own tests.
config :stateagent, :llm_token_batching, false

# A fixed Observatory token, so tests never generate a token file. Tests
# authenticate with StateagentWeb.ConnCase.log_in_operator/1.
config :stateagent, :observatory_token, "test-observatory-token"

# Mount the /dev routes so tests can check that they require an operator.
config :stateagent, dev_routes: true

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :stateagent, StateagentWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  # Public development-only value; production reads SECRET_KEY_BASE.
  secret_key_base: "kHlk+9SKElr4BtKCcDMOjstuwkQE9cmLo0I/H4XAxFv+Xgkgbgl6gv5vW/kp0mYb",
  server: false

# In test we don't send emails
config :stateagent, Stateagent.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
