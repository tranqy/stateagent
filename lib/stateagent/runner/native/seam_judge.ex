defmodule Stateagent.Runner.Native.SeamJudge do
  @moduledoc """
  The seam judge: a decision model (Kev or Jev, `Stateagent.LLM.SystemOne`)
  that answers one yes/no question at a tool-round boundary: "did this round
  finish a sub-task?". `Stateagent.Runner.Native.MidTurnIntegration` uses the
  answer as its `judge` trigger.

  It is **off by default**. Settings come from the session's `:seam_judge`
  option merged over `config :stateagent, :seam_judge` (the option wins
  key by key; `seam_judge: false` turns it off for one session):

    * `:enabled`: `true` to ask the judge (default `false`)
    * `:base_url`: the `/v1/systemone` server root (required unless a
      `:client` is given)
    * `:model`: the model field sent (default `#{inspect("kev-latest")}`)
    * `:api_key`: bearer token, if the server needs one
    * `:threshold`: integrate when P(yes) is at least this (default #{0.8}).
      Decision models are overconfident, so set it on held-out data.
    * `:timeout_ms`: bound on one call (default #{2_000})
    * `:max_state_bytes`: cap on the state sent (default #{12_000} bytes,
      inside Kev's validated 8K-token context with room for the question)
    * `:client`: a 2-arity fun `(body, settings) -> {:ok, response} |
      {:error, reason}` used instead of the HTTP client (tests)

  A failure, timeout or malformed answer is a "no": the threshold backstop
  still runs.
  """

  alias Stateagent.LLM.SystemOne

  @question_id "seam"
  @default_model "kev-latest"
  @default_threshold 0.8
  @default_timeout_ms 2_000
  @default_max_state_bytes 12_000
  @objective_bytes 2_000
  @truncated "…[truncated]"

  @doc """
  The judge's settings for loop `opts`, or `nil` when it is off or has
  nowhere to send a request.
  """
  @spec settings(keyword()) :: keyword() | nil
  def settings(opts) do
    case Keyword.get(opts, :seam_judge) do
      false ->
        nil

      session ->
        settings =
          Application.get_env(:stateagent, :seam_judge, [])
          |> Keyword.merge(List.wrap(session))

        if settings[:enabled] == true and
             (is_function(settings[:client], 2) or present?(settings[:base_url])),
           do: settings
    end
  end

  @doc "P(yes) at or above which the judge asks to integrate."
  @spec threshold(keyword()) :: number()
  def threshold(settings) do
    case settings[:threshold] do
      value when is_number(value) and value > 0 and value <= 1 -> value
      _other -> @default_threshold
    end
  end

  @doc "The model field sent."
  @spec model(keyword()) :: String.t()
  def model(settings), do: settings[:model] || @default_model

  @doc """
  The `/v1/systemone` request body for a round boundary: the state is the
  `objective` plus `last_round` (its assistant tool-call message and tool
  results), at most `:max_state_bytes` bytes.
  """
  @spec request_body(String.t(), [map()], keyword()) :: map()
  def request_body(objective, last_round, settings) do
    %{
      "model" => model(settings),
      "state" => state(objective || "", last_round, max_state_bytes(settings)),
      "questions" => %{
        @question_id => %{
          "type" => "noul",
          "instructions" =>
            "Did the agent's last tool round finish a sub-task of the objective, " <>
              "so its work so far can be summarized before it continues?",
          "criteria" => %{
            "true" => "The round completed a distinct sub-task; the next step starts new work.",
            "false" => "The round is partway through a sub-task, or only gathered input for it."
          }
        }
      }
    }
  end

  @doc """
  Asks the judge. Returns `{:ok, probability, response}` or
  `{:error, reason}`; the call never takes longer than `:timeout_ms` (plus a
  short grace) and never raises.
  """
  @spec ask(map(), keyword()) :: {:ok, float(), map()} | {:error, term()}
  def ask(body, settings) do
    timeout = timeout_ms(settings)
    client = settings[:client] || (&SystemOne.post/2)

    task =
      Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
        client.(body, Keyword.put(settings, :timeout_ms, timeout))
      end)

    case Task.yield(task, timeout + 100) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, response}} -> probability(response)
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, other} -> {:error, {:unexpected_client_result, other}}
      {:exit, reason} -> {:error, {:client_crashed, reason}}
      nil -> {:error, :timeout}
    end
  end

  defp probability(%{"answers" => %{@question_id => %{"noul" => p}}} = response)
       when is_number(p) and p >= 0 and p <= 1,
       do: {:ok, p / 1, response}

  defp probability(_response), do: {:error, :malformed_answer}

  defp state(objective, last_round, max_bytes) do
    head = "Objective:\n" <> truncate(objective, min(@objective_bytes, div(max_bytes, 4)))
    lines = Enum.flat_map(last_round, &round_lines/1)
    budget = max(max_bytes - byte_size(head) - byte_size("\n\nLast round:\n"), 0)
    per_line = if lines == [], do: 0, else: div(budget, length(lines))

    body = Enum.map_join(lines, "\n", &truncate(&1, max(per_line - 1, 0)))
    truncate(head <> "\n\nLast round:\n" <> body, max_bytes)
  end

  defp round_lines(%{"role" => "assistant"} = message) do
    text = if present?(message["content"]), do: ["assistant: " <> message["content"]], else: []

    calls =
      message
      |> Map.get("tool_calls", [])
      |> Enum.map(fn call ->
        function = call["function"] || %{}
        "call #{function["name"]}: #{arguments(function["arguments"])}"
      end)

    text ++ calls
  end

  defp round_lines(%{"role" => "tool"} = message),
    do: ["result: " <> to_text(message["content"])]

  defp round_lines(_message), do: []

  defp arguments(arguments) when is_binary(arguments), do: arguments
  defp arguments(arguments), do: to_text(arguments)

  defp to_text(value) when is_binary(value), do: value
  defp to_text(nil), do: ""
  defp to_text(value), do: Jason.encode!(value)

  defp truncate(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate(_text, max_bytes) when max_bytes <= byte_size(@truncated), do: ""

  defp truncate(text, max_bytes) do
    keep = max_bytes - byte_size(@truncated)

    text
    |> binary_part(0, keep)
    |> String.chunk(:valid)
    |> List.first("")
    |> Kernel.<>(@truncated)
  end

  defp max_state_bytes(settings) do
    case settings[:max_state_bytes] do
      value when is_integer(value) and value > 0 -> value
      _other -> @default_max_state_bytes
    end
  end

  defp timeout_ms(settings) do
    case settings[:timeout_ms] do
      value when is_integer(value) and value > 0 -> value
      _other -> @default_timeout_ms
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
