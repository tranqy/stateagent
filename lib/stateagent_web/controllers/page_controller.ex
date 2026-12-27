defmodule StateagentWeb.PageController do
  use StateagentWeb, :controller

  def home(conn, _params) do
    redirect(conn, to: ~p"/observatory")
  end
end
