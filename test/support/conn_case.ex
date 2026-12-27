defmodule StateagentWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use StateagentWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint StateagentWeb.Endpoint

      use StateagentWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import StateagentWeb.ConnCase
    end
  end

  setup tags do
    Stateagent.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Authenticates `conn` as the Observatory operator, the way a browser is
  after opening the token login link: the signed session carries the local
  operator identity and the current token's fingerprint.

  Use it directly, or as a setup callback: `setup :log_in_operator`.
  """
  def log_in_operator(%Plug.Conn{} = conn) do
    fingerprint =
      StateagentWeb.OperatorToken.fingerprint(StateagentWeb.OperatorToken.current())

    Phoenix.ConnTest.init_test_session(conn, %{
      "stateagent_operator" => "local",
      "stateagent_operator_token" => fingerprint
    })
  end

  def log_in_operator(%{conn: conn}), do: %{conn: log_in_operator(conn)}
end
