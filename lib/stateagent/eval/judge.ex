defmodule Stateagent.Eval.Judge do
  @moduledoc """
  Pairwise LLM judge for the evaluation probe.

  Scores two candidate response sets (one per context strategy) against a
  fixture rubric with the same provider model used for the agent runs,
  temperature 0.2, `response_format: json_object`. Candidate order is
  randomized per comparison to control position bias; the mapping is
  recorded so results can be un-wrapped. Raw request/response bodies are
  returned verbatim for the eval artifacts (harness I/O is recorded in
  artifacts, not on the event spine — the spine stays agent-activity-only).
  """

  alias Stateagent.LLM.ChatCompletions

  defstruct [:fixture_id, :rep, :arm_a, :arm_b, :winner, :criteria, :raw_request, :raw_response]

  @judge_temperature 0.2
  @max_tokens 4_096

  @doc """
  Runs one pairwise comparison. `responses_a`/`responses_b` are maps of
  turn number (as string, for JSON) to that turn's final response text;
  the arms are named via `:name_a`/`:name_b` (default the two strategies).
  Position (A vs B) is randomized; `:arm_a`/`:arm_b` in the returned
  struct record which strategy held which position.
  """
  def pairwise(fixture, responses_a, responses_b, opts \\ []) do
    name_a = Keyword.get(opts, :name_a, "full_conversation")
    name_b = Keyword.get(opts, :name_b, "summary_working_memory")

    {positions, mapping} =
      case :rand.uniform(2) do
        1 ->
          {[{responses_a, responses_b}, {name_a, name_b}], %{a: name_a, b: name_b}}

        2 ->
          {[{responses_b, responses_a}, {name_b, name_a}], %{a: name_b, b: name_a}}
      end

    [{resp_a, resp_b}, {pos_a, pos_b}] = positions

    body = judge_body(fixture, pos_a, resp_a, pos_b, resp_b)

    case call(body, 2) do
      {:ok, verdict, raw_request, raw_response} ->
        %__MODULE__{
          fixture_id: fixture.id,
          rep: Keyword.fetch!(opts, :rep),
          arm_a: mapping.a,
          arm_b: mapping.b,
          winner: verdict["winner"],
          criteria: verdict["criteria"],
          raw_request: raw_request,
          raw_response: raw_response
        }

      {:error, reason} ->
        %__MODULE__{
          fixture_id: fixture.id,
          rep: Keyword.fetch!(opts, :rep),
          arm_a: mapping.a,
          arm_b: mapping.b,
          winner: "judge_error",
          criteria: [%{"id" => "error", "error" => inspect(reason)}],
          raw_request: body,
          raw_response: nil
        }
    end
  end

  ## Internals

  defp judge_body(fixture, pos_a, resp_a, pos_b, resp_b) do
    %{
      "model" => ChatCompletions.default_model(),
      "stream" => false,
      "temperature" => @judge_temperature,
      "max_tokens" => @max_tokens,
      "response_format" => %{"type" => "json_object"},
      "messages" => [
        %{"role" => "system", "content" => judge_instructions(fixture)},
        %{
          "role" => "user",
          "content" =>
            Jason.encode!(%{
              "candidate_a" => %{"strategy" => pos_a, "responses_by_turn" => resp_a},
              "candidate_b" => %{"strategy" => pos_b, "responses_by_turn" => resp_b}
            })
        }
      ]
    }
  end

  defp judge_instructions(fixture) do
    criteria =
      fixture.rubric
      |> Enum.map_join("\n", fn %{id: id, criterion: text} -> "#{id}: #{text}" end)

    """
    You are an impartial evaluator comparing two AI assistant candidates (A and B) that \
    answered the same scripted multi-turn conversation under different internal context \
    strategies. Score ONLY the quality of each candidate's answers.

    The conversation script (user turns in order):
    #{script(fixture)}

    Rubric — score each criterion 0-10 for BOTH candidates, where 10 means fully \
    satisfied, 0 means violated or absent:
    #{criteria}

    Return one JSON object and no prose, with exactly this shape:
    {"criteria":[{"id":"R1","a_score":0,"b_score":0,"note":"at most 15 words"}],
     "winner":"a"|"b"|"tie",
     "reasoning":"at most 60 words"}

    Be strict: a candidate that misses a constraint, follows a superseded decision, or \
    fabricates details must lose points on the relevant criterion. Judge the responses \
    as given; do not assume unstated context.
    """
  end

  defp script(fixture) do
    fixture.turns
    |> Enum.with_index(1)
    |> Enum.map_join("\n\n", fn {turn, n} -> "Turn #{n} user: #{turn}" end)
  end

  defp call(body, attempts_left) do
    case ChatCompletions.create_chat_completion(body) do
      {:ok, response} ->
        content = get_in(response, ["choices", Access.at(0), "message", "content"]) || ""

        case decode_verdict(content) do
          {:ok, verdict} ->
            {:ok, verdict, body, response}

          {:error, _reason} when attempts_left > 1 ->
            call(body, attempts_left - 1)

          {:error, reason} ->
            {:error, {:decode, reason}}
        end

      {:error, _reason} when attempts_left > 1 ->
        call(body, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_verdict(content) do
    case Jason.decode(strip_fences(content)) do
      {:ok, %{"criteria" => criteria, "winner" => winner} = verdict} ->
        {:ok, Map.put(verdict, "criteria", criteria) |> Map.put("winner", winner)}

      {:ok, other} ->
        {:error, {:unexpected_shape, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp strip_fences(content) do
    trimmed = String.trim(content || "")

    stripped =
      case Regex.run(~r/^```(?:json)?\s*([\s\S]*?)\s*```$/, trimmed) do
        [_, inner] -> String.trim(inner)
        nil -> trimmed
      end

    # Tolerate stray prose around the object (and truncation artifacts) by
    # extracting the outermost JSON object when the full string won't decode.
    case Jason.decode(stripped) do
      {:ok, _decoded} ->
        stripped

      {:error, _reason} ->
        case Regex.run(~r/\{[\s\S]*\}/, stripped) do
          [candidate] -> candidate
          nil -> stripped
        end
    end
  end
end
