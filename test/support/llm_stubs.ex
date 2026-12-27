defmodule Stateagent.LLMStubs do
  @moduledoc """
  Req.Test helpers for stubbing OpenAI-compatible chat-completions
  endpoints in both modes.

  `respond/3` inspects the decoded request body: when it carries
  `"stream" => true` (the loop's default) the stub answers
  with an SSE feed derived from what would have been the non-streaming
  response — content fragmented into word-sized deltas, tool-call
  arguments split across chunks (the provider's real fragmentation),
  `finish_reason` on the last choice delta, usage in a trailing
  choices-less chunk — so every existing response builder doubles as a
  realistic streaming fixture and the loop's assembly path runs in every
  test. Otherwise it answers with plain JSON, as before.

  Each SSE event is sent as its own Plug chunk, so the decoder's
  cross-chunk buffering is exercised on every stubbed stream.
  `send_sse/2` serves an explicit list of chunk maps for tests that need
  wire-level control.
  """

  @doc "JSON or SSE depending on the request body's `stream` flag."
  def respond(conn, body, response) do
    if body["stream"] == true do
      send_sse(conn, response_to_chunks(response))
    else
      Req.Test.json(conn, response)
    end
  end

  @doc """
  Sends `chunks` (maps, verbatim `data:` payloads) as a chunked
  `text/event-stream` response, one SSE event per Plug chunk, terminated
  by `data: [DONE]`.
  """
  def send_sse(conn, chunks) do
    conn =
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    conn =
      Enum.reduce(chunks, conn, fn chunk, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, "data: " <> Jason.encode!(chunk) <> "\n\n")
        conn
      end)

    {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
    conn
  end

  @doc """
  Derives the SSE delta-chunk sequence for a response map in
  non-streaming shape — the inverse of
  `Stateagent.LLM.ChatCompletions.Stream.to_response/1`, deliberately
  fragmented.
  """
  def response_to_chunks(response) do
    choice =
      case response["choices"] |> List.wrap() |> List.first() do
        %{} = choice -> choice
        _other -> %{}
      end

    message = choice["message"] || %{}

    base = %{
      "id" => response["id"] || "chatcmpl-stub",
      "object" => "chat.completion.chunk",
      "model" => response["model"] || "stub-model"
    }

    deltas =
      [%{"delta" => %{"role" => "assistant"}}]
      |> Kernel.++(text_deltas(message["reasoning_content"], "reasoning_content"))
      |> Kernel.++(text_deltas(message["content"], "content"))
      |> Kernel.++(tool_call_deltas(message["tool_calls"]))
      |> Kernel.++([%{"delta" => %{}, "finish_reason" => choice["finish_reason"] || "stop"}])

    choice_chunks =
      Enum.map(deltas, fn delta ->
        Map.put(base, "choices", [%{"index" => 0} |> Map.merge(delta)])
      end)

    usage_chunks =
      if response["usage"] do
        [base |> Map.put("choices", []) |> Map.put("usage", response["usage"])]
      else
        []
      end

    choice_chunks ++ usage_chunks
  end

  defp text_deltas(nil, _field), do: []
  defp text_deltas("", _field), do: []

  defp text_deltas(text, field) do
    text
    |> then(&Regex.scan(~r/\S+\s*/, &1))
    |> List.flatten()
    |> Enum.map(fn fragment -> %{"delta" => %{field => fragment}} end)
  end

  # The wire reality: first delta carries id/type/name with empty
  # arguments; the arguments JSON then arrives in fragments keyed by the
  # tool call's index.
  defp tool_call_deltas(nil), do: []

  defp tool_call_deltas(calls) do
    calls
    |> Enum.with_index()
    |> Enum.flat_map(fn {call, index} ->
      function = call["function"] || %{}
      arguments = function["arguments"] || ""

      first = %{
        "delta" => %{
          "tool_calls" => [
            %{
              "index" => index,
              "id" => call["id"],
              "type" => call["type"] || "function",
              "function" => %{"name" => function["name"], "arguments" => ""}
            }
          ]
        }
      }

      fragments =
        Enum.map(argument_fragments(arguments), fn fragment ->
          %{
            "delta" => %{
              "tool_calls" => [
                %{"index" => index, "function" => %{"arguments" => fragment}}
              ]
            }
          }
        end)

      [first | fragments]
    end)
  end

  defp argument_fragments(""), do: []
  defp argument_fragments(args) when byte_size(args) <= 4, do: [args]

  defp argument_fragments(args) do
    mid = div(byte_size(args), 2)
    [binary_part(args, 0, mid), binary_part(args, mid, byte_size(args) - mid)]
  end
end
