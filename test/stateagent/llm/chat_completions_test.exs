defmodule Stateagent.LLM.ChatCompletionsTest do
  use ExUnit.Case, async: true

  alias Stateagent.LLM.ChatCompletions

  test "default model is the Fireworks tool-calling default" do
    assert ChatCompletions.default_model() == "accounts/fireworks/models/kimi-k3"
    assert ChatCompletions.default_max_tokens() == 4096
  end

  test "POSTs the body verbatim with bearer auth and decodes the response" do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      assert conn.method == "POST"
      # The Fireworks base_url carries the /inference/v1 path prefix.
      assert conn.request_path == "/inference/v1/chat/completions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-api-key"]

      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(raw) == %{"model" => "test-model", "max_tokens" => 4096}

      Req.Test.json(conn, %{
        "id" => "chatcmpl-1",
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => %{"role" => "assistant", "content" => "hi"}
          }
        ]
      })
    end)

    assert {:ok, response} =
             ChatCompletions.create_chat_completion(%{
               "model" => "test-model",
               "max_tokens" => 4096
             })

    assert response["id"] == "chatcmpl-1"
    assert [%{"finish_reason" => "stop"}] = response["choices"]
  end

  test "non-2xx responses return an api_error tuple" do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        400,
        Jason.encode!(%{
          "error" => %{"message" => "invalid request", "type" => "invalid_request_error"}
        })
      )
    end)

    assert {:error, {:api_error, 400, body}} =
             ChatCompletions.create_chat_completion(%{"model" => "x"})

    assert body["error"]["type"] == "invalid_request_error"
  end
end
