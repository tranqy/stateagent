defmodule Stateagent.Runner.Native.MidTurnIntegration do
  @moduledoc """
  Mid-turn context integration for `summary_working_memory` sessions.

  A turn with many tool rounds would otherwise grow its request without limit
  until the turn-end integration runs. This module is the native loop's
  `:round_boundary` hook (`Stateagent.Agent.Loop`). At each round boundary
  (every tool call of the round has its result) it asks its trigger policies
  whether to integrate now. When one says yes, it:

    1. runs `ContextCompiler.integrate_mid_turn/5` on the events up to the
       round's last `tool.result`, recording the trigger on every
       `context.integration.*` event;
    2. continues the turn from `system ++ [new projection] ++ [this turn's
       user message] ++ [the last round]`. The last round's assistant
       tool-call message and its tool results stay together; recent raw turns
       and earlier rounds are dropped because the projection now covers them.

  A failed integration leaves the messages unchanged and the turn continues;
  after #{2} failures in one turn it stops trying until the turn ends.

  ## Triggers

  Policies run in order and the first that asks wins.

  `threshold` (the backstop): the estimated outgoing request (messages
  plus tool definitions, `Stateagent.LLM.ContextWindow.estimate_tokens/1`)
  reaches the smaller of two limits:

    * a fraction of the model's context window: the
      `:context_integration_threshold` option, else `config :stateagent,
      :context_integration_threshold`, else #{0.6};
    * an absolute token cap: the `:context_integration_max_tokens` option,
      else `config :stateagent, :context_integration_max_tokens`, else
      #{128_000}.

  `false` or `nil` disables either limit on its own; with both disabled the
  trigger never fires.

  `checkpoint`: the round that just finished called the
  `Stateagent.Tools.Checkpoint` tool, meaning the model finished a sub-task.
  At most `:context_integration_max_checkpoints` checkpoint integrations are
  attempted per turn (the option, else `config :stateagent,
  :context_integration_max_checkpoints`, else #{3}); later checkpoint calls
  in the turn are ignored. `false`, `nil` or `0` disables the trigger.

  `judge` (off by default): a decision model, `Stateagent.Runner.Native.SeamJudge`,
  is asked "did this round finish a sub-task?" on the objective plus the
  last round, and says yes with P(yes) at or above its threshold. Every call
  is recorded as `context.integration.judge` (request, response, P(yes),
  decision, latency). A failure or timeout counts as a no, so only the
  threshold backstop is left; after two failures in a turn the judge is not
  asked again until the turn ends.

  A policy is only consulted when compacting would actually shrink the
  request, so a turn whose one remaining round is still over the threshold
  does not integrate every round.
  """

  alias Stateagent.Agent.ContextCompiler
  alias Stateagent.Agent.ContextProjection
  alias Stateagent.Agent.Loop
  alias Stateagent.Events
  alias Stateagent.LLM.ContextWindow
  alias Stateagent.Runner.Native.ContextState
  alias Stateagent.Runner.Native.SeamJudge
  alias Stateagent.Tools
  alias Stateagent.Tools.Checkpoint

  @default_threshold 0.6
  @default_max_tokens 128_000
  @default_max_checkpoints 3
  @max_failures_per_turn 2
  @max_judge_failures_per_turn 2

  @enforce_keys [:projection]
  defstruct [:projection, integrations: 0, failures: 0, checkpoints: 0, judge_failures: 0]

  @type t :: %__MODULE__{
          projection: ContextProjection.t(),
          integrations: non_neg_integer(),
          failures: non_neg_integer(),
          checkpoints: non_neg_integer(),
          judge_failures: non_neg_integer()
        }

  @doc "The default threshold, as a fraction of the context window."
  def default_threshold, do: @default_threshold

  @doc "The default absolute cap on the estimated request, in tokens."
  def default_max_tokens, do: @default_max_tokens

  @doc "The default number of checkpoint integrations allowed per turn."
  def default_max_checkpoints, do: @default_max_checkpoints

  @doc """
  Adds the `:round_boundary` hook to loop `opts`, starting from `projection`.
  """
  @spec put_hook(keyword(), ContextProjection.t()) :: keyword()
  def put_hook(opts, %ContextProjection{} = projection) do
    opts
    |> Keyword.put(:round_boundary, &boundary(&1, &2, opts))
    |> Keyword.put(:round_boundary_acc, %__MODULE__{projection: projection})
  end

  @doc false
  def boundary(_boundary, nil, _opts), do: {:cont, nil}

  def boundary(boundary, %__MODULE__{} = acc, opts) do
    # Shrinking is checked first, so no policy (in particular the judge's
    # network call) runs when integrating could not help.
    with true <- acc.failures < @max_failures_per_turn,
         {:ok, compacted} <- compact(boundary.messages, acc.projection),
         true <- smaller?(compacted, boundary.messages) do
      case decide(boundary, acc, opts) do
        {{:integrate, trigger, detail}, acc} ->
          integrate(boundary, count_trigger(acc, trigger), trigger, detail, opts)

        {:skip, acc} ->
          {:cont, acc}
      end
    else
      _skip -> {:cont, acc}
    end
  end

  @doc """
  The turn's messages in the shape `ContextState` expects after a turn that
  was compacted mid-turn, with the newest projection.

  Returns `{messages, prefix_length, projection}`: `messages` and
  `prefix_length` are unchanged unless an integration rewrote the list, and
  `projection` is `nil` when no mid-turn integration succeeded.
  """
  @spec finalize(t() | nil, [map()], non_neg_integer(), boolean()) ::
          {[map()], non_neg_integer(), ContextProjection.t() | nil}
  def finalize(%__MODULE__{integrations: n} = acc, messages, prefix_length, first_turn)
      when n > 0 do
    case turn_start(messages) do
      nil ->
        {messages, prefix_length, acc.projection}

      start when first_turn ->
        # `ContextState.from_first_turn/2` keeps leading system messages and
        # treats the rest as the turn, so drop the projection message.
        {system_messages(messages) ++ Enum.drop(messages, start), prefix_length, acc.projection}

      start ->
        {messages, start, acc.projection}
    end
  end

  def finalize(_acc, messages, prefix_length, _first_turn), do: {messages, prefix_length, nil}

  # Trigger policies, in order; the first that asks to integrate wins. The
  # judge is last because it is the only one that calls out.
  defp policies, do: [&threshold/3, &checkpoint/3, &judge/3]

  # Returns `{decision, acc}`; a policy returns a decision, or `{:skip, acc}`
  # to update the accumulator.
  defp decide(boundary, acc, opts) do
    Enum.reduce_while(policies(), {:skip, acc}, fn policy, {:skip, acc} ->
      case policy.(boundary, acc, opts) do
        {:integrate, _trigger, _detail} = decision -> {:halt, {decision, acc}}
        {{:integrate, _trigger, _detail} = decision, acc} -> {:halt, {decision, acc}}
        {:skip, acc} -> {:cont, {:skip, acc}}
        :skip -> {:cont, {:skip, acc}}
      end
    end)
  end

  # Asks the seam judge whether the round finished a sub-task.
  # Every call is recorded as `context.integration.judge`. A failure is a
  # "no"; after two in one turn the judge is not asked again until it ends.
  defp judge(boundary, acc, opts) do
    with [_ | _] = settings <- SeamJudge.settings(opts),
         true <- acc.judge_failures < @max_judge_failures_per_turn,
         {:ok, user, last_round} <- turn_parts(boundary.messages) do
      body = SeamJudge.request_body(objective(acc.projection, user), last_round, settings)
      started = System.monotonic_time(:millisecond)
      result = SeamJudge.ask(body, settings)
      latency = System.monotonic_time(:millisecond) - started
      threshold = SeamJudge.threshold(settings)

      {decision, acc} =
        case result do
          {:ok, p, _response} when p >= threshold -> {"integrate", acc}
          {:ok, _p, _response} -> {"skip", acc}
          {:error, _reason} -> {"failed", %{acc | judge_failures: acc.judge_failures + 1}}
        end

      judged = emit_judged(boundary, body, result, decision, threshold, latency, settings)

      case {decision, result} do
        {"integrate", {:ok, p, _response}} ->
          {{:integrate, "judge",
            %{
              "model" => SeamJudge.model(settings),
              "probability" => p,
              "threshold" => threshold,
              "judge_event_id" => judged,
              "latency_ms" => latency
            }}, acc}

        _no ->
          {:skip, acc}
      end
    else
      _off -> :skip
    end
  end

  defp objective(%ContextProjection{objective: objective}, _user)
       when is_binary(objective) and objective != "",
       do: objective

  defp objective(_projection, %{"content" => content}) when is_binary(content), do: content
  defp objective(_projection, _user), do: ""

  defp turn_parts(messages) do
    with start when is_integer(start) <- turn_start(messages),
         [user | rounds] <- Enum.drop(messages, start),
         [_ | _] = last_round <- last_round(rounds) do
      {:ok, user, last_round}
    else
      _other -> :error
    end
  end

  defp emit_judged(boundary, body, result, decision, threshold, latency, settings) do
    {probability, response, error} =
      case result do
        {:ok, p, response} -> {p, response, nil}
        {:error, reason} -> {nil, nil, inspect(reason, limit: 20, printable_limit: 500)}
      end

    {:ok, event} =
      Events.emit(
        boundary.session_id,
        "context.integration.judge",
        %{
          "trigger" => "judge",
          "turn" => boundary.turn,
          "round" => boundary.next_round,
          "model" => SeamJudge.model(settings),
          "threshold" => threshold,
          "probability" => probability,
          "decision" => decision,
          "latency_ms" => latency,
          "error" => error,
          "state_bytes" => byte_size(body["state"]),
          "raw" => %{"request" => body, "response" => response}
        },
        causation_id: boundary.cause_id,
        correlation_id: Map.get(boundary, :correlation_id),
        provenance:
          Events.provenance(:harness, "seam_judge",
            initiated_by: Events.actor(:agent, "native"),
            runner: Events.actor(:runner, "native")
          )
      )

    event.event_id
  end

  # Fires at min(fraction x window, max_tokens), over whichever limits are
  # enabled. `"limit"` names the one that fired; on a tie, the fraction.
  defp threshold(boundary, _acc, opts) do
    fraction = threshold_fraction(opts)
    max_tokens = threshold_max_tokens(opts)
    window = ContextWindow.for_model(boundary.model, opts)
    fraction_tokens = fraction && trunc(window * fraction)

    case effective_limit(fraction_tokens, max_tokens) do
      nil ->
        :skip

      {limit_name, limit} ->
        estimated = estimate_request(boundary.messages, opts)

        if estimated >= limit do
          {:integrate, "threshold",
           %{
             "model" => boundary.model,
             "context_window" => window,
             "threshold" => fraction,
             "fraction_tokens" => fraction_tokens,
             "max_tokens" => max_tokens,
             "limit" => limit_name,
             "threshold_tokens" => limit,
             "estimated_tokens" => estimated
           }}
        else
          :skip
        end
    end
  end

  # The round that just finished called the checkpoint tool, and the turn
  # has checkpoint integrations left.
  defp checkpoint(boundary, acc, opts) do
    with max when is_integer(max) <- max_checkpoints(opts),
         true <- acc.checkpoints < max,
         {:ok, call} <- checkpoint_call(boundary.messages) do
      {:integrate, "checkpoint",
       %{
         "tool_use_id" => call["id"],
         "completed" => call |> call_input() |> Checkpoint.note(),
         "checkpoint" => acc.checkpoints + 1,
         "max_checkpoints" => max
       }}
    else
      _skip -> :skip
    end
  end

  @doc """
  Loop `opts` with the checkpoint tool added to `:exclude_tools`, unless
  `mid_turn?` (the session runs this hook, i.e. `summary_working_memory`) and
  the checkpoint trigger is enabled. Elsewhere a checkpoint call would do
  nothing, so the tool is not offered.
  """
  @spec offer_checkpoint_tool(keyword(), boolean()) :: keyword()
  def offer_checkpoint_tool(opts, mid_turn?) do
    if mid_turn? and max_checkpoints(opts) do
      opts
    else
      Keyword.update(
        opts,
        :exclude_tools,
        [Checkpoint.name()],
        &Enum.uniq([Checkpoint.name() | &1])
      )
    end
  end

  defp max_checkpoints(opts) do
    value = setting(opts, :context_integration_max_checkpoints, @default_max_checkpoints)
    if is_integer(value) and value > 0, do: value
  end

  # The boundary's messages end with this round's assistant tool-call message
  # and its results, so the last tool-call message is this round's.
  defp checkpoint_call(messages) do
    messages
    |> Enum.filter(&tool_call_message?/1)
    |> List.last()
    |> case do
      nil ->
        :error

      message ->
        message["tool_calls"]
        |> Enum.find(&(get_in(&1, ["function", "name"]) == Checkpoint.name()))
        |> case do
          nil -> :error
          call -> {:ok, call}
        end
    end
  end

  defp call_input(call) do
    case get_in(call, ["function", "arguments"]) do
      arguments when is_binary(arguments) ->
        case Jason.decode(arguments) do
          {:ok, input} when is_map(input) -> input
          _invalid -> %{}
        end

      arguments when is_map(arguments) ->
        arguments

      _other ->
        %{}
    end
  end

  defp count_trigger(acc, "checkpoint"), do: %{acc | checkpoints: acc.checkpoints + 1}
  defp count_trigger(acc, _trigger), do: acc

  defp effective_limit(nil, nil), do: nil
  defp effective_limit(fraction_tokens, nil), do: {"fraction", fraction_tokens}
  defp effective_limit(nil, max_tokens), do: {"max_tokens", max_tokens}

  defp effective_limit(fraction_tokens, max_tokens) when fraction_tokens <= max_tokens,
    do: {"fraction", fraction_tokens}

  defp effective_limit(_fraction_tokens, max_tokens), do: {"max_tokens", max_tokens}

  defp threshold_fraction(opts) do
    value = setting(opts, :context_integration_threshold, @default_threshold)
    if is_number(value) and value > 0 and value <= 1, do: value
  end

  defp threshold_max_tokens(opts) do
    value = setting(opts, :context_integration_max_tokens, @default_max_tokens)
    if is_integer(value) and value > 0, do: value
  end

  defp setting(opts, key, default) do
    Keyword.get_lazy(opts, key, fn -> Application.get_env(:stateagent, key, default) end)
  end

  defp integrate(boundary, acc, trigger, detail, opts) do
    mid_turn = %{
      event_id: boundary.cause_id,
      trigger: trigger,
      round: boundary.next_round,
      detail: detail
    }

    case ContextCompiler.integrate_mid_turn(
           boundary.session_id,
           acc.projection,
           boundary.turn,
           mid_turn,
           opts
         ) do
      {:ok, projection, completed_id} ->
        {:ok, messages} = compact(boundary.messages, projection)

        {:replace, messages, completed_id,
         %{acc | projection: projection, integrations: acc.integrations + 1}}

      {:error, _reason} ->
        {:cont, %{acc | failures: acc.failures + 1}}
    end
  end

  # system ++ [projection] ++ [turn's user message] ++ [last round]
  defp compact(messages, projection) do
    with start when is_integer(start) <- turn_start(messages),
         [user | rounds] <- Enum.drop(messages, start),
         [_ | _] = last_round <- last_round(rounds) do
      state = %ContextState{
        projection: projection,
        system_messages: system_messages(messages),
        recent_turns: []
      }

      {prefix, prefix_length} = ContextState.assemble(state, "")
      {:ok, Enum.take(prefix, prefix_length) ++ [user | last_round]}
    else
      _other -> :error
    end
  end

  defp smaller?(compacted, messages),
    do: ContextWindow.estimate_tokens(compacted) < ContextWindow.estimate_tokens(messages)

  # Counts the tool definitions this loop actually sends.
  defp estimate_request(messages, opts) do
    definitions = opts |> Loop.excluded_tools() |> Tools.definitions()
    ContextWindow.estimate_tokens(messages) + ContextWindow.estimate_tokens(definitions)
  end

  defp system_messages(messages), do: Enum.take_while(messages, &(&1["role"] == "system"))

  # The native loop adds no user messages inside a turn, so the turn begins
  # at the last user message.
  defp turn_start(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reduce(nil, fn
      {%{"role" => "user"}, index}, _acc -> index
      _other, acc -> acc
    end)
  end

  # The newest assistant tool-call message and everything after it (its tool
  # results), so a call is never separated from its result.
  defp last_round(rounds) do
    rounds
    |> Enum.with_index()
    |> Enum.filter(fn {message, _index} -> tool_call_message?(message) end)
    |> List.last()
    |> case do
      nil -> []
      {_message, index} -> Enum.drop(rounds, index)
    end
  end

  defp tool_call_message?(%{"role" => "assistant", "tool_calls" => [_ | _]}), do: true
  defp tool_call_message?(_message), do: false
end
