defmodule StateagentWeb.Router do
  use StateagentWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {StateagentWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug StateagentWeb.BrowserCors
  end

  # The Observatory is the operator's control plane over the event spine
  # (start sessions, approve tool calls, browse directories), so every
  # request must prove an operator: HTTP Basic auth when `:observatory_auth`
  # credentials are configured, the Observatory token otherwise. See
  # StateagentWeb.OperatorAuth.
  pipeline :require_operator do
    plug StateagentWeb.OperatorAuth
  end

  scope "/", StateagentWeb do
    pipe_through [:browser, :require_operator]

    get "/", PageController, :home
  end

  scope "/browser", StateagentWeb do
    pipe_through :api

    options "/artifacts/:upload_id", BrowserArtifactController, :preflight
    put "/artifacts/:upload_id", BrowserArtifactController, :create
    get "/artifacts/:artifact_ref", BrowserArtifactController, :show
  end

  # The Observatory: the always-on window into the event spine. This is
  # the product, not a dev tool — it is mounted in every environment.
  # The `live_session` on_mount guard re-verifies the plug-stamped operator
  # identity for every mount, so no LiveView here can be reached from a
  # socket that did not pass the `:require_operator` pipeline.
  scope "/observatory", StateagentWeb.Observatory do
    pipe_through [:browser, :require_operator]

    live_session :observatory,
      on_mount: {StateagentWeb.OperatorAuth, :ensure_authenticated} do
      live "/", SessionsLive
      live "/projects", ProjectsLive
      live "/personas", PersonasLive
      live "/delegation", DelegationLive
      live "/session/:id", SessionLive
      live "/firehose", FirehoseLive

      # The learning surface: prose guide + read-only viewer over lib/ so
      # every concept links to the code that implements it (works from
      # another machine, unlike editor links).
      live "/guide", GuideLive
      live "/source/*path", SourceLive
    end
  end

  # Other scopes may use custom stacks.
  # scope "/api", StateagentWeb do
  #   pipe_through :api
  # end

  # LiveDashboard and the Swoosh mailbox preview, in development only. They
  # need the same operator login as the Observatory: a same-host proxy can
  # expose the dev server too.
  if Application.compile_env(:stateagent, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through [:browser, :require_operator]

      live_dashboard "/dashboard",
        metrics: StateagentWeb.Telemetry,
        on_mount: [{StateagentWeb.OperatorAuth, :ensure_authenticated}]

      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
