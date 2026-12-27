defmodule Stateagent.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      StateagentWeb.Telemetry,
      Stateagent.Repo,
      # Batched persistence for streamed llm.token deltas (broadcast first,
      # flushed in FIFO batches). Starts after the Repo, so a graceful
      # shutdown flushes remaining events before the Repo stops.
      Stateagent.Events.TokenBuffer,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:stateagent, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:stateagent, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Stateagent.PubSub},
      # Agent harness: session discovery, session processes, tool/loop tasks.
      # Sessions are :temporary — a finished or crashed session is history
      # (its record is the event log), never restarted.
      {Registry, keys: :unique, name: Stateagent.AgentRegistry},
      # Graceful-cancel handles, keyed by session id (see Stateagent.Cancel).
      # Duplicate: a session may hold several OS-level handles at once.
      {Registry, keys: :duplicate, name: Stateagent.CancelRegistry},
      # Before the sessions, so it stops after them: a session shutting down
      # still has to signal the OS work its tasks registered.
      {Task.Supervisor, name: Stateagent.ToolTaskSupervisor},
      {DynamicSupervisor, name: Stateagent.SessionSupervisor, strategy: :one_for_one},
      Stateagent.Delegation.Lifecycle,
      Stateagent.Browser.Broker,
      # Reaps external CLI trees recorded on the event spine that outlived
      # their owners (task crash, node restart). Runs one orphan sweep at boot.
      Stateagent.ProcessLedger,
      Stateagent.Runner.OpenCode.Server,
      # Start to serve requests, typically the last entry
      StateagentWeb.Endpoint
    ]

    # Dev-only firehose pretty-printer (see config/dev.exs)
    children =
      if Application.get_env(:stateagent, :start_console_logger, false) do
        children ++ [{Stateagent.Events.ConsoleLogger, []}]
      else
        children
      end

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Stateagent.Supervisor]

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      # Log the Observatory login URL once the endpoint is serving.
      :ok = StateagentWeb.OperatorToken.announce()
      {:ok, pid}
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    StateagentWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp skip_migrations? do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
