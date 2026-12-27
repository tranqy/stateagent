defmodule Stateagent.LLM.ChatCompletions.StreamTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.LLM.ChatCompletions.Stream
  alias Stateagent.LLMStubs

  @model "accounts/fireworks/models/kimi-k3"

  defp accumulate(acc, chunk), do: Stream.accumulate(acc, chunk)

  # ── Pure decoder: byte mechanics ──────────────────────────────────────────

  describe "decode_stream/2" do
    test "decodes a complete stream split at every byte boundary" do
      sse = full_stream()

      assert {events, ""} = feed_every_byte(sse)
      assert events == decode_all_at_once(sse)

      assert [
               {:chunk, %{"choices" => [%{"delta" => %{"role" => "assistant"}}]}},
               {:chunk, %{"choices" => [%{"delta" => %{"content" => "Hel"}}]}},
               {:chunk, %{"choices" => [%{"delta" => %{"content" => "lo"}}]}},
               {:chunk, %{"choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]}},
               :done
             ] = events
    end

    test "holds a cross-chunk JSON tail in the buffer until complete" do
      first = ~s(data: {"choices":[{"index":0,"delta":{"cont)
      second = ~s(ent":"Hi"}}]}\n\n) <> "data: [DONE]\n\n"

      assert {[], ^first} = Stream.decode_stream("", first)

      assert {[{:chunk, %{"choices" => [%{"delta" => %{"content" => "Hi"}}]}}, :done], ""} =
               Stream.decode_stream(first, second)
    end

    test "trims CRLF terminators from data lines" do
      {events, tail} =
        Stream.decode_stream(
          "",
          ~s(data: {"choices":[{"delta":{"content":"Hi"}}]}\r\n\r\ndata: [DONE]\r\n)
        )

      assert tail == ""
      assert events == [{:chunk, %{"choices" => [%{"delta" => %{"content" => "Hi"}}]}}, :done]
    end

    test "drops comment lines and non-data SSE fields" do
      sse = """
      : keep-alive
      event: chunk
      id: 42
      retry: 3000
      data: {"choices":[{"delta":{"content":"Hi"}}]}

      data: [DONE]

      """

      {events, tail} = Stream.decode_stream("", sse)
      assert tail == ""
      assert events == [{:chunk, %{"choices" => [%{"delta" => %{"content" => "Hi"}}]}}, :done]
    end

    test "accepts [DONE] with any spacing around it" do
      for done <- [
            "data: [DONE]\n\n",
            "data:[DONE]\n\n",
            "data: [DONE] \n\n",
            "data:  [DONE]\r\n\r\n"
          ] do
        assert {[{:chunk, %{}}, :done], ""} = Stream.decode_stream("", "data: {}\n\n" <> done)
      end
    end

    test "reports data lines that are not JSON objects" do
      assert {[{:malformed, "not-json"}, {:malformed, "[1]"}, :done], ""} =
               Stream.decode_stream("", "data: not-json\n\ndata: [1]\n\ndata: [DONE]\n\n")
    end

    test "keeps a trailing unterminated line as the new buffer" do
      assert {[{:chunk, %{}}, :done], "new-li"} =
               Stream.decode_stream("", "data: {}\n\ndata: [DONE]\n\nnew-li")
    end
  end

  # ── Pure assembly: fragment recombination ─────────────────────────────────

  describe "accumulate/2 and to_response/1" do
    test "reassembles content, reasoning, interleaved tool-call fragments, finish reason, and usage" do
      acc =
        Stream.new_acc()
        |> accumulate(%{
          "id" => "chatcmpl-1",
          "model" => @model,
          "choices" => [%{"index" => 0, "delta" => %{"role" => "assistant"}}]
        })
        |> accumulate(chunk_delta(%{"reasoning_content" => "thin"}))
        |> accumulate(chunk_delta(%{"content" => "Hel"}))
        |> accumulate(chunk_delta(%{"content" => "lo"}))
        |> accumulate(
          chunk_delta(%{
            "tool_calls" => [
              %{
                "index" => 0,
                "id" => "call_1",
                "type" => "function",
                "function" => %{"name" => "read_file", "arguments" => ""}
              },
              %{
                "index" => 1,
                "id" => "call_2",
                "type" => "function",
                "function" => %{"name" => "write_file", "arguments" => ""}
              }
            ]
          })
        )
        # The provider's real fragmentation: argument fragments arrive keyed
        # by the tool call's index, interleaved across calls.
        |> accumulate(tool_arguments(1, ~s({"path":"b"})))
        |> accumulate(tool_arguments(0, ~s({"path")))
        |> accumulate(tool_arguments(0, ~s(:"a") <> ~s(})))
        |> accumulate(chunk_delta(%{"reasoning_content" => "king"}))
        |> accumulate(%{
          "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "tool_calls"}]
        })
        # Usage-only chunk: empty choices, usage payload.
        |> accumulate(%{
          "choices" => [],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
        })

      assert Stream.error(acc) == nil

      assert Stream.to_response(acc) == %{
               "id" => "chatcmpl-1",
               "object" => "chat.completion",
               "model" => @model,
               "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15},
               "choices" => [
                 %{
                   "index" => 0,
                   "finish_reason" => "tool_calls",
                   "message" => %{
                     "role" => "assistant",
                     "content" => "Hello",
                     "reasoning_content" => "thinking",
                     "tool_calls" => [
                       %{
                         "id" => "call_1",
                         "type" => "function",
                         "function" => %{"name" => "read_file", "arguments" => ~s({"path":"a"})}
                       },
                       %{
                         "id" => "call_2",
                         "type" => "function",
                         "function" => %{"name" => "write_file", "arguments" => ~s({"path":"b"})}
                       }
                     ]
                   }
                 }
               ]
             }
    end

    test "a stream with no tool calls or reasoning omits those message keys" do
      acc =
        Stream.new_acc()
        |> accumulate(%{
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => "Hi"}, "finish_reason" => "stop"}
          ]
        })

      message = Stream.to_response(acc)["choices"] |> hd() |> Map.fetch!("message")
      refute Map.has_key?(message, "tool_calls")
      refute Map.has_key?(message, "reasoning_content")
    end

    test "folds an error chunk into the accumulator" do
      error = %{"code" => 504, "message" => "upstream timeout"}
      acc = Stream.new_acc() |> accumulate(%{"error" => error})
      assert Stream.error(acc) == error
    end
  end

  # ── Client error contract, through the real Req pipeline ─────────────────
  # The stub layer (LLMStubs.send_sse/2) sends each SSE event as its own Plug
  # chunk, so these run the client's `into:` handling against realistic wire
  # arrivals.

  describe "stream_chat_completion/3 error contract" do
    test "delivers decoded chunks in arrival order and assembles the response" do
      stub_sse([content_chunk("Hel"), content_chunk("lo"), finish_chunk()])

      assert {:ok, response} =
               ChatCompletions.stream_chat_completion(%{"stream" => true}, fn chunk ->
                 send(self(), {:chunk, chunk})
               end)

      assert_receive {:chunk, %{"choices" => [%{"delta" => %{"content" => "Hel"}}]}}
      assert_receive {:chunk, %{"choices" => [%{"delta" => %{"content" => "lo"}}]}}
      assert_receive {:chunk, %{"choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]}}

      message = response["choices"] |> hd() |> Map.fetch!("message")
      assert message["content"] == "Hello"
      assert response["usage"] == nil
    end

    test "returns the in-stream error payload instead of an assembled response" do
      error = %{"code" => 504, "message" => "upstream timeout"}

      stub_sse([content_chunk("partial"), %{"error" => error}])

      assert {:error, {:stream_error, ^error}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true}, fn chunk ->
                 send(self(), {:chunk, chunk})
               end)

      # Ordinary deltas still stream through as they arrive; only the error
      # chunk is withheld from on_delta.
      assert_receive {:chunk, %{"choices" => [%{"delta" => %{"content" => "partial"}}]}}
      refute_receive {:chunk, %{"error" => ^error}}
    end

    test "returns the transport exception when the connection dies mid-stream" do
      Req.Test.stub(ChatCompletions, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)
        |> then(fn conn ->
          {:ok, conn} = Plug.Conn.chunk(conn, sse_event(content_chunk("partial")))
          Req.Test.transport_error(conn, :closed)
        end)
      end)

      assert {:error, %Req.TransportError{reason: :closed}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true}, fn chunk ->
                 send(self(), {:chunk, chunk})
               end)

      # Req.Test simulates the failure before any body streaming, so no
      # delta reaches on_delta under the stub; the contract pinned here is
      # the returned transport exception itself.
      refute_receive {:chunk, _}
    end

    test "a stream that ends without a finish reason is an error, not a short answer" do
      for tail <- ["", "data: [DONE]\n\n"] do
        stub_raw(sse_event(content_chunk("partial")) <> tail)

        assert {:error, {:protocol_error, detail}} =
                 ChatCompletions.stream_chat_completion(%{"stream" => true}, fn chunk ->
                   send(self(), {:chunk, chunk})
                 end)

        assert detail =~ "ended before"
        assert_receive {:chunk, %{"choices" => [%{"delta" => %{"content" => "partial"}}]}}
      end
    end

    test "an empty finish reason does not finish a stream" do
      stub_sse([
        content_chunk("half"),
        %{"choices" => [%{"delta" => %{}, "finish_reason" => ""}]}
      ])

      assert {:error, {:protocol_error, "the stream ended before" <> _}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true})
    end

    test "an empty finish reason does not replace a real one" do
      stub_sse([
        content_chunk("whole"),
        finish_chunk(),
        %{"choices" => [%{"delta" => %{}, "finish_reason" => ""}]}
      ])

      assert {:ok, %{"choices" => [%{"finish_reason" => "stop"}]}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true})
    end

    test "tool calls without an id get one each" do
      call = &%{"index" => &1, "id" => &2, "function" => %{"name" => "list_dir"}}
      stub_sse([chunk_delta(%{"tool_calls" => [call.(0, ""), call.(1, nil)]}), finish_chunk()])

      assert {:ok, response} = ChatCompletions.stream_chat_completion(%{"stream" => true})
      assert :ok = ChatCompletions.validate_response(response)
      assert [%{"id" => first}, %{"id" => second}] = tool_calls(response)
      assert first != second
    end

    test "an empty id in a later fragment does not replace the real one" do
      stub_sse([
        chunk_delta(%{
          "tool_calls" => [
            %{
              "index" => 0,
              "id" => "call_1",
              "type" => "function",
              "function" => %{"name" => "x"}
            }
          ]
        }),
        chunk_delta(%{
          "tool_calls" => [
            %{"index" => 0, "id" => "", "type" => "", "function" => %{"arguments" => "{}"}}
          ]
        }),
        finish_chunk()
      ])

      assert {:ok, response} = ChatCompletions.stream_chat_completion(%{"stream" => true})
      assert [%{"id" => "call_1", "type" => "function"}] = tool_calls(response)
    end

    defp tool_calls(response),
      do: get_in(response, ["choices", Access.at(0), "message", "tool_calls"])

    test "a finished stream needs neither [DONE] nor a last newline" do
      stub_raw(sse_event(content_chunk("whole")) <> String.trim(sse_event(finish_chunk())))

      assert {:ok, %{"choices" => [%{"finish_reason" => "stop", "message" => message}]}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true})

      assert message["content"] == "whole"
    end

    test "unreadable data fails the stream even when it finishes" do
      stub_raw(sse_event(content_chunk("a")) <> "data: {\"cho\n\n" <> sse_event(finish_chunk()))

      assert {:error, {:protocol_error, "undecodable" <> _}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true})
    end

    test "chunks of the wrong shape are errors and are not delivered" do
      for chunk <- [
            %{"choices" => ["text"]},
            chunk_delta("text"),
            chunk_delta(%{"tool_calls" => ["call"]}),
            chunk_delta(%{"tool_calls" => [%{"index" => "x"}]}),
            chunk_delta(%{"tool_calls" => [%{"function" => "f"}]})
          ] do
        stub_sse([chunk, finish_chunk()])

        assert {:error, {:protocol_error, "unexpected chunk shape" <> _}} =
                 ChatCompletions.stream_chat_completion(%{"stream" => true}, fn chunk ->
                   send(self(), {:delivered, chunk})
                 end)
      end

      refute_received {:delivered, _}
    end

    test "a null error field is not an error" do
      stub_sse([Map.put(content_chunk("ok"), "error", nil), finish_chunk()])

      assert {:ok, %{"choices" => [%{"message" => %{"content" => "ok"}}]}} =
               ChatCompletions.stream_chat_completion(%{"stream" => true})
    end
  end

  describe "create_chat_completion/2" do
    test "gives tool calls without an id one, and keeps the ids there are" do
      calls = [%{"id" => "call_1"}, %{"id" => ""}, %{"function" => %{"name" => "list_dir"}}]
      body = response(%{"content" => nil, "tool_calls" => calls})
      Req.Test.stub(ChatCompletions, &Req.Test.json(&1, body))

      assert {:ok, response} = ChatCompletions.create_chat_completion(%{})
      assert :ok = ChatCompletions.validate_response(response)
      assert [%{"id" => "call_1"}, %{"id" => second}, %{"id" => third}] = tool_calls(response)
      assert second != third
    end
  end

  describe "validate_response/1" do
    test "accepts text and tool-call responses" do
      assert :ok = ChatCompletions.validate_response(response(%{"content" => "hi"}))

      assert :ok =
               ChatCompletions.validate_response(
                 response(%{"content" => nil, "tool_calls" => [%{"id" => "c", "function" => 1}]})
               )
    end

    test "rejects bodies the loop cannot use" do
      good = response(%{"content" => "hi"})

      for bad <- [
            "text",
            %{},
            %{"choices" => "garbage"},
            %{"choices" => []},
            %{"choices" => [%{"finish_reason" => "stop"}]},
            put_in(good, ["choices", Access.at(0), "finish_reason"], nil),
            put_in(good, ["choices", Access.at(0), "finish_reason"], ""),
            response(%{"content" => 1}),
            response(%{"tool_calls" => %{}}),
            response(%{"tool_calls" => [%{"function" => %{}}]}),
            Map.put(good, "usage", []),
            Map.put(good, "usage", %{"prompt_tokens" => "10"})
          ] do
        assert {:error, {:protocol_error, _}} = ChatCompletions.validate_response(bad)
      end
    end

    defp response(message),
      do: %{"choices" => [%{"finish_reason" => "stop", "message" => message}]}
  end

  # ── Fixtures and helpers ──────────────────────────────────────────────────

  defp chunk_delta(delta), do: %{"choices" => [%{"index" => 0, "delta" => delta}]}

  defp tool_arguments(index, arguments),
    do:
      chunk_delta(%{
        "tool_calls" => [%{"index" => index, "function" => %{"arguments" => arguments}}]
      })

  defp content_chunk(text), do: chunk_delta(%{"content" => text})

  defp finish_chunk,
    do: %{"choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}]}

  defp sse_event(chunk), do: "data: " <> Jason.encode!(chunk) <> "\n\n"

  defp stub_sse(chunks),
    do: Req.Test.stub(ChatCompletions, fn conn -> LLMStubs.send_sse(conn, chunks) end)

  defp stub_raw(body) do
    Req.Test.stub(ChatCompletions, fn conn ->
      conn = Plug.Conn.put_resp_content_type(conn, "text/event-stream")
      Plug.Conn.send_resp(conn, 200, body)
    end)
  end

  # A realistic event sequence: comment, role announcement, content deltas,
  # a CRLF-terminated line, and the sentinel.
  defp full_stream do
    """
    : keep-alive
    data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{"role":"assistant"}}]}

    event: ping
    data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{"content":"Hel"}}]}\r\n
    data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{"content":"lo"}}]}

    data: {"id":"chatcmpl-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

    data: [DONE]

    """
  end

  defp feed_every_byte(data, buffer \\ "", acc \\ []) do
    case data do
      "" ->
        {Enum.reverse(acc), buffer}

      <<byte, rest::binary>> ->
        {events, buffer} = Stream.decode_stream(buffer, <<byte>>)
        feed_every_byte(rest, buffer, Enum.reverse(events, acc))
    end
  end

  defp decode_all_at_once(sse) do
    {events, ""} = Stream.decode_stream("", sse)
    events
  end
end
