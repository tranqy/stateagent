# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :stateagent,
  ecto_repos: [Stateagent.Repo],
  generators: [timestamp_type: :utc_datetime]

# SQLite connection pragmas for the event spine: the log takes a
# committed INSERT per event (batched for streamed tokens), and concurrent
# sessions race the single SQLite writer. `synchronous: :normal` keeps
# durability under WAL without a full fsync per commit;
# `default_transaction_mode: :immediate` takes the write lock at BEGIN so
# read-fold-write sequences (the materialized per-session summaries) cannot
# lose updates between writers; `busy_timeout` rides out writer contention
# instead of failing emits with SQLITE_BUSY.
config :stateagent, Stateagent.Repo,
  synchronous: :normal,
  default_transaction_mode: :immediate,
  busy_timeout: 10_000

# Configure the endpoint
config :stateagent, StateagentWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: StateagentWeb.ErrorHTML, json: StateagentWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Stateagent.PubSub,
  live_view: [signing_salt: "boCmwZ7L"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# OpenAI-compatible chat-completions client (Stateagent.LLM.ChatCompletions),
# pointed at Fireworks AI by default. base_url can be any OpenAI-compatible
# endpoint (vLLM, Ollama, Together, ...). At VM boot, runtime.exs snapshots
# FIREWORKS_API_KEY into the :api_key key while preserving these defaults.
config :stateagent, :llm,
  base_url: "https://api.fireworks.ai/inference/v1",
  model: "accounts/fireworks/models/kimi-k3",
  max_tokens: 4096

# Context windows (tokens) by model id, for the native mid-turn integration
# threshold (Stateagent.LLM.ContextWindow). Unlisted models fall back to a
# conservative 32_768. kimi-k3: 1,048,576 tokens as served by Fireworks
# (https://fireworks.ai/models/fireworks/kimi-k3).
config :stateagent, :context_windows, %{
  "accounts/fireworks/models/kimi-k3" => 1_048_576
}

# Optional static override for the native loop's system prompt. When unset,
# Stateagent.Agent.SystemPrompt assembles the default at call time; a
# per-call `system:` option always wins, and `system: false` disables the
# system message entirely.
#
#     config :stateagent, :system_prompt, "You are ..."

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :stateagent, Stateagent.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  stateagent: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  stateagent: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
