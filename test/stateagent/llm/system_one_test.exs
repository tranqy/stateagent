defmodule Stateagent.LLM.SystemOneTest do
  use ExUnit.Case, async: true

  alias Stateagent.LLM.SystemOne

  @settings [
    base_url: "http://kev.test",
    api_key: "judge-key",
    plug: {Req.Test, SystemOne}
  ]

  test "posts the body verbatim to /v1/systemone with a bearer token" do
    body = %{"model" => "kev-latest", "state" => "s", "questions" => %{}}

    Req.Test.stub(SystemOne, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/systemone"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer judge-key"]
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(raw) == body
      Req.Test.json(conn, %{"answers" => %{"seam" => %{"type" => "noul", "noul" => 0.9}}})
    end)

    assert {:ok, %{"answers" => %{"seam" => %{"noul" => 0.9}}}} = SystemOne.post(body, @settings)
  end

  test "sends no authorization header without a key" do
    Req.Test.stub(SystemOne, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      Req.Test.json(conn, %{"answers" => %{}})
    end)

    assert {:ok, _} = SystemOne.post(%{}, Keyword.delete(@settings, :api_key))
  end

  test "a non-2xx response is an api error" do
    Req.Test.stub(SystemOne, fn conn ->
      conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"detail" => "state too long"})
    end)

    assert {:error, {:api_error, 422, %{"detail" => "state too long"}}} =
             SystemOne.post(%{}, @settings)
  end

  test "a transport failure is an error" do
    Req.Test.stub(SystemOne, &Req.Test.transport_error(&1, :timeout))
    assert {:error, %Req.TransportError{reason: :timeout}} = SystemOne.post(%{}, @settings)
  end

  test "refuses to send without a base url" do
    assert {:error, :missing_base_url} = SystemOne.post(%{}, base_url: nil)
    assert {:error, :missing_base_url} = SystemOne.post(%{}, [])
  end
end
