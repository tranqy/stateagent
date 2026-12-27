defmodule StateagentWeb.PageControllerTest do
  use StateagentWeb.ConnCase

  test "GET / sends a logged-in operator to the Observatory", %{conn: conn} do
    %{conn: conn} = log_in_operator(%{conn: conn})
    assert conn |> get(~p"/") |> redirected_to() == "/observatory"
  end

  test "GET / still needs a login", %{conn: conn} do
    assert conn |> get(~p"/") |> response(401)
  end
end
