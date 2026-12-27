defmodule Stateagent.LLM.ChatCompletions do
  @moduledoc """
  Thin Req-based client for OpenAI-compatible chat-completions APIs,
  pointed at Fireworks AI by default.

  Deliberately dumb: takes a fully-built request body map, POSTs it, and
  returns the decoded response body map. It does not build messages, does
  not loop, and does not emit events — that is `Stateagent.Agent.Loop`'s
  job, so that the exact wire payloads pass through the loop (and onto the
  event spine) verbatim. The one addition: a tool call that arrives without
  an id is given one, because its result is matched to it by id.

  ## Streaming

  `stream_chat_completion/3` POSTs a body that carries `"stream" => true`
  and consumes the `text/event-stream` response via Req's `into:` fun:
  each decoded SSE delta chunk is handed to the caller's `on_delta` fun in
  arrival order (the loop emits one `llm.token` event per chunk), and the
  fragments are re-assembled
  (`Stateagent.LLM.ChatCompletions.Stream`) into the shape of a
  non-streaming response — assembled final message plus the trailing
  `usage` chunk — which is returned as `{:ok, response}` exactly like
  `create_chat_completion/2`, so the loop's response handling and the
  `llm.response` event shape are identical for both modes.

  ## Configuration

      config :stateagent, :llm,
        base_url: "https://api.fireworks.ai/inference/v1",
        model: "accounts/fireworks/models/kimi-k3",
        max_tokens: 4096

  The API key is read from the `:api_key` config key populated at VM boot.
  A per-call `:api_key` option takes precedence. `base_url` can point at any
  OpenAI-compatible endpoint (vLLM, Ollama, Together, ...).

  For tests, set `plug: {Req.Test, Stateagent.LLM.ChatCompletions}` in the
  config and stub responses with
  `Req.Test.stub(Stateagent.LLM.ChatCompletions, fun)` — no request ever
  touches the network.
  """

  alias Stateagent.LLM.ChatCompletions.Stream

  @chat_completions_path "/chat/completions"

  @default_base_url "https://api.fireworks.ai/inference/v1"
  @default_model "accounts/fireworks/models/kimi-k3"
  @default_max_tokens 4096
  @default_receive_timeout 120_000

  @doc "The configured default model (default: `#{@default_model}`)."
  @spec default_model() :: String.t()
  def default_model, do: config()[:model] || @default_model

  @doc "The configured default `max_tokens` for a single response."
  @spec default_max_tokens() :: pos_integer()
  def default_max_tokens, do: config()[:max_tokens] || @default_max_tokens

  @doc """
  POSTs a chat-completions request body (string-keyed map, sent verbatim
  as JSON).

  Returns:

    * `{:ok, response_body}` — decoded JSON map for a 2xx response
    * `{:error, {:api_error, status, body}}` — non-2xx HTTP response
    * `{:error, :missing_api_key}` — no key in the boot-loaded config
    * `{:error, exception}` — transport-level failure
  """
  @spec create_chat_completion(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_chat_completion(body, opts \\ []) when is_map(body) do
    config = config()

    case api_key(opts, config) do
      nil ->
        {:error, :missing_api_key}

      api_key ->
        [
          base_url: config[:base_url] || @default_base_url,
          url: @chat_completions_path,
          method: :post,
          json: body,
          headers: [{"authorization", "Bearer " <> api_key}],
          receive_timeout: config[:receive_timeout] || @default_receive_timeout,
          retry: false
        ]
        |> maybe_put_plug(config[:plug])
        |> Req.new()
        |> Req.request()
        |> handle_result()
    end
  end

  @doc """
  POSTs a streaming chat-completions request body (it must carry
  `"stream" => true` — sent verbatim, so the wire request the loop emits
  shows it) and consumes the SSE response.

  `on_delta` (1-arity) is called with each decoded delta chunk map — the
  verbatim `data:` payload of one SSE event, in arrival order — while the
  response streams. Chunks carrying an `"error"` key are not delivered.

  Returns:

    * `{:ok, assembled}` — the delta fragments assembled into the shape of
      a non-streaming response body (`choices[0].message` + `usage`), so
      callers handle both modes uniformly
    * `{:error, {:api_error, status, body}}` — non-2xx HTTP response
    * `{:error, {:stream_error, error}}` — an error payload delivered
      inside a 200 stream (`data: {"error": ...}`)
    * `{:error, {:protocol_error, detail}}` — a 200 stream that carried
      unreadable data or ended without a `finish_reason`. Whatever arrived is
      an unfinished answer and is never returned as a complete one
    * `{:error, :missing_api_key}` / `{:error, exception}` — as in
      `create_chat_completion/2`
  """
  @spec stream_chat_completion(map(), (map() -> any()), keyword()) ::
          {:ok, map()} | {:error, term()}
  def stream_chat_completion(body, on_delta \\ fn _chunk -> :ok end, opts \\ [])
      when is_map(body) and is_function(on_delta, 1) do
    config = config()

    case api_key(opts, config) do
      nil ->
        {:error, :missing_api_key}

      api_key ->
        ref = make_ref()

        into = fn {:data, data}, {req, resp} ->
          state = req.private[:stateagent_stream]
          {state, chunks} = feed(state, data)
          Enum.each(chunks, on_delta)
          Process.put(ref, state)
          {:cont, {put_in(req.private[:stateagent_stream], state), resp}}
        end

        req =
          [
            base_url: config[:base_url] || @default_base_url,
            url: @chat_completions_path,
            method: :post,
            json: body,
            headers: [
              {"authorization", "Bearer " <> api_key},
              {"accept", "text/event-stream"}
            ],
            receive_timeout: config[:receive_timeout] || @default_receive_timeout,
            retry: false,
            into: into
          ]
          |> maybe_put_plug(config[:plug])
          |> Req.new()

        req = put_in(req.private[:stateagent_stream], initial_stream_state())

        try do
          case Req.request(req) do
            {:ok, %Req.Response{status: status}} ->
              handle_stream_result(status, Process.delete(ref), on_delta)

            {:error, exception} ->
              {:error, exception}
          end
        after
          Process.delete(ref)
        end
    end
  end

  @doc """
  Checks that a response body has the shape the loop relies on: one choice
  with a message and a `finish_reason`, text content, integer token counts,
  and an id on every tool call. What a tool call asks for is not checked
  here; with an id, the model can be told what was wrong with it.
  """
  @spec validate_response(term()) :: :ok | {:error, {:protocol_error, String.t()}}
  def validate_response(%{"choices" => [%{"message" => %{} = message} = choice | _]} = response) do
    cond do
      choice["finish_reason"] in [nil, ""] or not is_binary(choice["finish_reason"]) ->
        protocol_error("finish_reason is missing")

      not text?(message["content"]) ->
        protocol_error("message content is not text")

      not tool_calls?(message["tool_calls"]) ->
        protocol_error("a tool call has no usable id")

      not usage?(response["usage"]) ->
        protocol_error("usage is not a map of token counts")

      true ->
        :ok
    end
  end

  def validate_response(_response), do: protocol_error("the response has no message")

  # A result is matched to its call by id, so a call needs one even when the
  # provider sent none.
  defp put_missing_tool_call_ids(%{"choices" => [_ | _] = choices} = response),
    do: %{response | "choices" => Enum.map(choices, &put_choice_ids/1)}

  defp put_missing_tool_call_ids(response), do: response

  defp put_choice_ids(%{"message" => %{"tool_calls" => [_ | _] = calls}} = choice),
    do: put_in(choice, ["message", "tool_calls"], Enum.map(calls, &put_call_id/1))

  defp put_choice_ids(choice), do: choice

  defp put_call_id(%{} = call) do
    if call["id"] in [nil, ""],
      do: Map.put(call, "id", "call_" <> Ecto.UUID.generate()),
      else: call
  end

  defp put_call_id(call), do: call

  defp protocol_error(detail), do: {:error, {:protocol_error, detail}}

  defp text?(content), do: is_nil(content) or is_binary(content)

  defp tool_calls?(nil), do: true

  defp tool_calls?(calls) when is_list(calls),
    do: Enum.all?(calls, &match?(%{"id" => <<_, _::binary>>}, &1))

  defp tool_calls?(_calls), do: false

  defp usage?(nil), do: true

  defp usage?(%{} = usage) do
    Enum.all?(["prompt_tokens", "completion_tokens"], fn key ->
      is_nil(usage[key]) or is_integer(usage[key])
    end)
  end

  defp usage?(_usage), do: false

  defp initial_stream_state do
    %{buffer: "", raw: [], acc: Stream.new_acc()}
  end

  # Feeds raw SSE bytes into the decoder/accumulator. Returns the new
  # state plus the freshly completed delta chunks to deliver.
  defp feed(state, data) do
    {events, buffer} = Stream.decode_stream(state.buffer, data)

    {acc, chunks} =
      Enum.reduce(events, {state.acc, []}, fn
        :done, acc_chunks ->
          acc_chunks

        event, {acc, chunks} ->
          acc = Stream.accumulate(acc, event)
          deliver? = Stream.error(acc) == nil and Stream.malformed(acc) == nil
          {acc, if(deliver?, do: [elem(event, 1) | chunks], else: chunks)}
      end)

    {%{state | buffer: buffer, raw: [data | state.raw], acc: acc}, Enum.reverse(chunks)}
  end

  # No body arrived at all.
  defp handle_stream_result(status, nil, on_delta),
    do: handle_stream_result(status, initial_stream_state(), on_delta)

  defp handle_stream_result(status, state, on_delta) when status in 200..299 do
    # The last line may arrive without its newline.
    {%{acc: acc}, chunks} = feed(state, "\n")
    Enum.each(chunks, on_delta)

    cond do
      Stream.error(acc) != nil ->
        {:error, {:stream_error, Stream.error(acc)}}

      Stream.malformed(acc) != nil ->
        protocol_error(Stream.malformed(acc))

      not Stream.finished?(acc) ->
        protocol_error("the stream ended before the response was finished")

      true ->
        {:ok, acc |> Stream.to_response() |> put_missing_tool_call_ids()}
    end
  end

  defp handle_stream_result(status, state, _on_delta) do
    raw = state.raw |> Enum.reverse() |> IO.iodata_to_binary()

    body =
      case Jason.decode(raw) do
        {:ok, decoded} -> decoded
        {:error, _} -> raw
      end

    {:error, {:api_error, status, body}}
  end

  defp handle_result({:ok, %Req.Response{status: status, body: body}})
       when status in 200..299,
       do: {:ok, put_missing_tool_call_ids(body)}

  defp handle_result({:ok, %Req.Response{status: status, body: body}}),
    do: {:error, {:api_error, status, body}}

  defp handle_result({:error, exception}), do: {:error, exception}

  defp api_key(opts, config) do
    Keyword.get(opts, :api_key) || config[:api_key]
  end

  defp maybe_put_plug(req_opts, nil), do: req_opts
  defp maybe_put_plug(req_opts, plug), do: Keyword.put(req_opts, :plug, plug)

  defp config, do: Application.get_env(:stateagent, :llm, [])
end
