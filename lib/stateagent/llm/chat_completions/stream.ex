defmodule Stateagent.LLM.ChatCompletions.Stream do
  @moduledoc """
  SSE wire mechanics for OpenAI-compatible streaming chat completions:
  incremental decoding of the `text/event-stream` byte stream into delta
  chunks, and assembly of those fragments back into the shape of a
  non-streaming response.

  ## Wire shape

  A streaming response is a sequence of SSE events, each one line of the
  form `data: <json>` terminated by a blank line, ending with the sentinel
  `data: [DONE]`. Each JSON payload is a `chat.completion.chunk` object:
  `choices[0].delta` carries *only what changed* — a fragment of
  `content`, a fragment of `tool_calls` (keyed by `index`, with the call
  id/type/name in the first fragment and the arguments JSON split across
  the rest), a fragment of `reasoning_content` for reasoning models — and
  `finish_reason` arrives on the last choice delta. When the request set
  `stream_options: {"include_usage": true}`, a final chunk with empty
  `choices` carries `usage`.

  Because bytes do not arrive line-aligned, `decode_stream/2` keeps the
  unterminated tail between calls; because deltas are fragments,
  `accumulate/2` + `to_response/1` rebuild the whole message before the
  loop dispatches anything. Both are pure functions — the caller owns the
  threading.

  ## Why assemble at all

  The rest of the system speaks non-streaming shapes: the transcript fold
  reads `raw.choices[0].message.content`, resume rebuilds messages from
  `raw.choices[0].message`, stats sum `raw.usage`. `to_response/1`
  produces exactly that shape — assembled final message plus usage — so
  `llm.response` keeps its contract (only `llm.*` raw payloads
  are provider-specific, and their shape is stable per provider) while
  `llm.token` events carry each verbatim delta chunk as it arrived.
  """

  @type sse_event :: {:chunk, map()} | {:malformed, String.t()} | :done

  @doc """
  Incrementally decodes SSE bytes into events.

  Takes the unterminated tail from the previous call plus the fresh bytes;
  returns the complete events seen and the new tail to carry forward.
  Lines that are not `data:` payloads (SSE comments like `: keep-alive`,
  `event:`/`id:`/`retry:` fields, blank separators) are dropped. A `data:`
  payload that is not a JSON object becomes `{:malformed, payload}`: part of
  the answer is missing, so the stream can't be assembled into a whole one.
  """
  @spec decode_stream(String.t(), binary()) :: {[sse_event()], String.t()}
  def decode_stream(buffer, data) when is_binary(buffer) and is_binary(data) do
    lines = String.split(buffer <> data, "\n")
    {complete, [rest]} = Enum.split(lines, -1)
    events = complete |> Enum.map(&String.trim_trailing(&1, "\r")) |> Enum.flat_map(&parse_line/1)
    {events, rest}
  end

  defp parse_line("data:" <> payload), do: payload |> String.trim() |> decode_payload()
  defp parse_line(_other), do: []

  defp decode_payload("[DONE]"), do: [:done]
  defp decode_payload(""), do: []

  defp decode_payload(json) do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> [{:chunk, map}]
      _other -> [{:malformed, json}]
    end
  end

  @type tool_call_acc :: %{
          id: String.t() | nil,
          type: String.t() | nil,
          name: [String.t()],
          arguments: [String.t()]
        }

  @type acc :: %{
          id: String.t() | nil,
          model: String.t() | nil,
          content: [String.t()],
          reasoning: [String.t()],
          reasoning?: boolean(),
          tool_calls: %{non_neg_integer() => tool_call_acc()},
          finish_reason: String.t() | nil,
          usage: map() | nil,
          error: term() | nil,
          malformed: String.t() | nil
        }

  @doc "The empty assembly accumulator."
  @spec new_acc() :: acc()
  def new_acc do
    %{
      id: nil,
      model: nil,
      content: [],
      reasoning: [],
      reasoning?: false,
      tool_calls: %{},
      finish_reason: nil,
      usage: nil,
      error: nil,
      malformed: nil
    }
  end

  @doc """
  Folds one verbatim delta chunk into the accumulator: appends content /
  reasoning fragments, merges tool-call fragments by their `index` (the
  provider's reassembly key), and captures `finish_reason` and the final
  `usage` chunk. Chunks that carry an `"error"` key are folded as errors —
  see `error/1`. A chunk of the wrong shape, or a `{:malformed, _}` decoder
  event, marks the whole assembly — see `malformed/1`.
  """
  @spec accumulate(acc(), map() | sse_event()) :: acc()
  def accumulate(acc, {:chunk, chunk}), do: accumulate(acc, chunk)
  def accumulate(acc, {:malformed, data}), do: malformed(acc, "undecodable stream data", data)

  def accumulate(acc, %{"error" => error}) when not is_nil(error), do: %{acc | error: error}

  def accumulate(acc, chunk) do
    if well_formed?(chunk),
      do: accumulate_chunk(acc, chunk),
      else: malformed(acc, "unexpected chunk shape", chunk)
  end

  defp malformed(acc, what, data) do
    detail = "#{what}: #{inspect(data, limit: 20, printable_limit: 200)}"
    %{acc | malformed: acc.malformed || detail}
  end

  defp well_formed?(chunk) do
    chunk["choices"]
    |> List.wrap()
    |> Enum.all?(fn
      %{"delta" => %{} = delta} -> delta["tool_calls"] |> List.wrap() |> Enum.all?(&fragment?/1)
      %{"delta" => delta} when not is_nil(delta) -> false
      choice -> is_map(choice)
    end)
  end

  defp fragment?(%{} = call) do
    is_integer(call["index"] || 0) and is_map(call["function"] || %{})
  end

  defp fragment?(_call), do: false

  defp accumulate_chunk(acc, chunk) do
    acc = %{acc | id: chunk["id"] || acc.id, model: chunk["model"] || acc.model}
    acc = %{acc | usage: chunk["usage"] || acc.usage}

    choices = chunk["choices"] |> List.wrap()

    Enum.reduce(choices, acc, fn choice, acc ->
      acc = %{acc | finish_reason: present(choice["finish_reason"]) || acc.finish_reason}
      accumulate_delta(acc, choice["delta"] || %{})
    end)
  end

  defp accumulate_delta(acc, delta) do
    acc =
      if is_binary(delta["content"]),
        do: %{acc | content: [delta["content"] | acc.content]},
        else: acc

    acc =
      if is_binary(delta["reasoning_content"]) do
        %{acc | reasoning: [delta["reasoning_content"] | acc.reasoning], reasoning?: true}
      else
        acc
      end

    case delta["tool_calls"] do
      calls when is_list(calls) -> Enum.reduce(calls, acc, &accumulate_tool_call/2)
      _other -> acc
    end
  end

  defp accumulate_tool_call(call, acc) do
    index = call["index"] || 0

    entry =
      Map.get_lazy(acc.tool_calls, index, fn ->
        %{id: nil, type: nil, name: [], arguments: []}
      end)

    function = call["function"] || %{}

    entry = %{
      entry
      | id: present(call["id"]) || entry.id,
        type: present(call["type"]) || entry.type,
        name: append_fragment(entry.name, function["name"]),
        arguments: append_fragment(entry.arguments, function["arguments"])
    }

    %{acc | tool_calls: Map.put(acc.tool_calls, index, entry)}
  end

  # Some providers send "" where others leave a field out.
  defp present(""), do: nil
  defp present(value), do: value

  defp append_fragment(iolist, fragment) when is_binary(fragment), do: [fragment | iolist]
  defp append_fragment(iolist, _other), do: iolist

  @doc """
  The folded error, if any delta chunk carried one (some providers report
  mid-stream errors as `data: {"error": ...}` on a 200 stream).
  """
  @spec error(acc()) :: term() | nil
  def error(acc), do: acc.error

  @doc "What was unreadable in the stream, if anything was."
  @spec malformed(acc()) :: String.t() | nil
  def malformed(acc), do: acc.malformed

  @doc "Whether the model finished its answer, as opposed to the stream just ending."
  @spec finished?(acc()) :: boolean()
  def finished?(acc), do: is_binary(acc.finish_reason)

  @doc """
  Renders the accumulator as a non-streaming `chat.completion`-shaped map:
  `choices[0].message` with the concatenated content (plus
  `reasoning_content` when the model streamed any — kept verbatim under
  the field name the provider used), tool calls sorted by their stream
  index with arguments re-joined into one JSON string, and `usage` when
  the stream delivered it. This is what lands in `llm.response` raw.
  """
  @spec to_response(acc()) :: map()
  def to_response(acc) do
    message =
      %{"role" => "assistant", "content" => join(acc.content)}
      |> maybe_put_reasoning(acc)
      |> maybe_put_tool_calls(acc)

    response = %{
      "id" => acc.id,
      "object" => "chat.completion",
      "model" => acc.model,
      "choices" => [
        %{"index" => 0, "finish_reason" => acc.finish_reason, "message" => message}
      ]
    }

    if acc.usage, do: Map.put(response, "usage", acc.usage), else: response
  end

  defp maybe_put_reasoning(message, %{reasoning?: true} = acc),
    do: Map.put(message, "reasoning_content", join(acc.reasoning))

  defp maybe_put_reasoning(message, _acc), do: message

  defp maybe_put_tool_calls(message, %{tool_calls: tool_calls}) when map_size(tool_calls) == 0,
    do: message

  defp maybe_put_tool_calls(message, acc) do
    calls =
      acc.tool_calls
      |> Enum.sort_by(fn {index, _entry} -> index end)
      |> Enum.map(fn {_index, entry} ->
        %{
          "id" => entry.id,
          "type" => entry.type || "function",
          "function" => %{
            "name" => join(entry.name),
            "arguments" => join(entry.arguments)
          }
        }
      end)

    Map.put(message, "tool_calls", calls)
  end

  defp join(iodata), do: iodata |> Enum.reverse() |> IO.iodata_to_binary()
end
