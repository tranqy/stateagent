defmodule Stateagent.Agent.Loop do
  @moduledoc """
  The turn executor: a plain module that drives one complete agent **turn**
  (one user message through to the model's final text for it) against an
  OpenAI-compatible chat-completions API (Fireworks by default), emitting
  every step through the event spine (`Stateagent.Events`):

      session.started  (run/2 only, first turn — the session's birth)
      turn.started
      llm.request      (raw request body verbatim under "raw")
      llm.token        (one per streamed SSE delta chunk, streaming mode only)
      llm.retry        (one per transient-error retry, with delay + reason)
      llm.response     (raw response body verbatim under "raw")
      tool.call
      permission.check (pending → allowed/denied, for approval-requiring tools)
      tool.result
      ... (repeat rounds until "stop") ...
      turn.completed   (final_text + per-turn usage)

  ## Streaming

  Rounds stream by default (`:stream` option, default `true`; follow the
  `:cancel_grace_ms` knob pattern — an `Application.get_env(:stateagent,
  :llm_stream)` fallback, no config file entry). A streaming round sends
  `"stream" => true` + `"stream_options" => %{"include_usage" => true}` in
  the request body, emits one `llm.token` event per SSE delta chunk (raw
  payload = the verbatim chunk), and still emits `llm.response`
  whose raw is the *assembled* final message + usage in non-streaming
  shape — so the transcript fold, resume, stats, and turn.completed usage
  are identical in both modes. The operator watches live, which is the
  point of the tool; `stream: false` restores the single-request mode.
  Tool-call deltas arrive fragmented across chunks and are assembled
  before any `tool.call` is dispatched.

  ## Turn vs. round vs. session

  A **session** is the whole conversation (owned by
  `Stateagent.Agent.Session`, which holds messages between turns). A
  **turn** is one `run/2`/`run_turn/2` invocation: user message in, final
  assistant text out. A **round** is one LLM round-trip within a turn; a
  turn with tool calls takes several rounds. The `:max_turns` option is —
  for historical naming reasons — the per-turn *round* budget.

  `run/2` is first-turn sugar: it emits `session.started`, resolves the
  system prompt (`Stateagent.Agent.SystemPrompt` — this is the ONLY place
  resolution happens), builds the initial messages, and delegates to the
  turn executor. `run_turn/2` re-enters with full history that already
  contains the system message and never resolves prompts, so later turns
  can never drift from the first.

  The loop emits **no** `session.ended`: session lifecycle (close, cancel,
  idle timeout) belongs to `Stateagent.Agent.Session`. A standalone
  `run/2` simply leaves the log idle after `turn.completed`.

  Tools come from the `Stateagent.Tools` registry and execute in unlinked,
  bounded tasks under `Stateagent.ToolTaskSupervisor` (`:tool_timeout_ms`
  app env, default 10 min): a tool that raises or hangs is terminated and
  converted into a synthetic `is_error` tool result the model can react to,
  so one bad tool can neither crash nor permanently block the session.
  Before executing a tool whose
  module declares `requires_approval?() == true`, the loop emits a
  `permission.check` event with `"status" => "pending"`, calls the
  injected `:on_permission` callback (which may block — that is the
  permission gate), and emits a second `permission.check` with the
  decision. A denied call never executes; the model receives an
  `is_error` tool result instead and the loop continues.

  Failures (API errors, unknown tools, malformed tool-call arguments) emit
  `error` events; an unknown tool or undecodable arguments JSON is returned
  to the model as an error tool result rather than crashing. The round
  budget guard (default #{25}) emits `turn.paused` and returns an opaque
  continuation containing the complete post-tool-call state. The harness can
  extend that same turn by calling `extend_turn/3`; only a final model answer
  emits `turn.completed`.
  API/transport errors emit only the `error`: no `turn.completed`, and a
  trailing `error` stays the terminal marker for a dead session. Transient
  API errors (429/5xx/transport) are retried first with bounded exponential
  backoff (`:llm_max_retries`, default 2), each attempt recorded as an
  `llm.retry` event; a streaming attempt that already emitted `llm.token`
  chunks is never retried.

  The loop emits; everything else subscribes — watch a run live via the
  dev ConsoleLogger or replay it with `Stateagent.Events.list_session/1`.
  """

  alias Stateagent.Agent.LoopContinuation
  alias Stateagent.Agent.OrchestrationMode
  alias Stateagent.Agent.SystemPrompt
  alias Stateagent.Cancel
  alias Stateagent.Events
  alias Stateagent.Events.Sessions
  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.Redaction
  alias Stateagent.Tools
  alias Stateagent.Workspaces.Workspace

  @default_max_turns 25

  @doc """
  Runs the **first turn** of a fresh session for `prompt`.

  Emits `session.started` (the session's birth: opening prompt + config),
  resolves the system prompt, builds `[system?, user]`, and runs the turn
  (`turn.started` … `turn.completed`).

  Options:

    * `:session_id` — reuse an existing session id (default: generated)
    * `:model` — model id (default: `ChatCompletions.default_model/0`)
    * `:max_tokens` — per-response cap (default: `ChatCompletions.default_max_tokens/0`)
    * `:max_turns` — LLM round-trip budget *per turn* (default: #{@default_max_turns})
    * `:stream` — stream LLM responses over SSE, emitting `llm.token` per
      delta chunk (default: `Application.get_env(:stateagent, :llm_stream)`,
      falling back to `true` — no config file entry, same knob pattern as
      Session's `:cancel_grace_ms`)
    * `:system` — system prompt control: a string is sent verbatim as the
      leading system message; `false` sends no system message at all (bare
      loop); when absent, `Stateagent.Agent.SystemPrompt.resolve/2` applies
      the configured `:stateagent, :system_prompt` override or assembles
      the default. This resolution belongs to the native loop layer —
      external runners (Phase 4) bring their own prompts — and happens
      ONLY here, never in `run_turn/2`.
    * `:pipeline_stage_count` — declared serial-pipeline stage count used as
      the default delegation `max_budget` when no explicit ceiling is present
    * `:on_permission` — 1-arity gate fun called with
      `%{session_id: sid, tool_use_id: id, name: name, input: input}`
      before executing an approval-requiring tool; must emit the pending
      `permission.check` event (see `pending_payload/1`) once ready to
      accept a decision, may block, and must return `:allow` or `:deny`.
      Without a gate every such tool is denied. Pass `:allow` instead of a
      function to approve them all without asking — only for callers that
      accept any command the model writes.
    * `:round_boundary` — optional 2-arity hook called at each round
      boundary (after a round's tool results, before the next request) with
      `%{session_id:, turn:, next_round:, messages:, cause_id:, correlation_id:,
      model:}` and
      the accumulator. It returns `{:cont, acc}` to keep the messages, or
      `{:replace, messages, cause_id, acc}` to continue the turn from a new
      message list (the native runner's mid-turn context integration). The
      final accumulator is returned as `:round_boundary_acc` in the result
      and carried by a paused turn's continuation.
    * `:round_boundary_acc` — the hook's initial accumulator (default `nil`)
    * `:exclude_tools` — tool names this loop does not offer (default `[]`):
      they are left out of each request's `tools` list and the default
      system prompt's tool guidance, and a call to one is refused as an
      unknown tool. A non-empty `"tool_allowlist"` in `:persona_snapshot`
      excludes every tool it does not name

  Returns `{:ok, %{session_id: id, messages: messages, final_text: text,
  stop_reason: reason, turn: n}}` on completion, `{:error, reason}`
  after emitting an `error` event, or `{:error, :max_turns_exceeded,
  continuation}` when the round budget pauses the turn.
  """
  @spec run(String.t(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:error, term(), LoopContinuation.t()}
  def run(prompt, opts \\ []) when is_binary(prompt) do
    session_id = Keyword.get_lazy(opts, :session_id, &Stateagent.Agent.generate_session_id/0)
    config = build_config(opts)

    config =
      if config.emit_session_started do
        correlation_id = config.correlation_id || Ecto.UUID.generate()

        {:ok, event} =
          Events.emit(
            session_id,
            "session.started",
            %{
              "prompt" => prompt,
              "model" => config.model,
              "max_tokens" => config.max_tokens,
              "max_turns" => config.max_turns
            },
            event_opts(config, :harness, "session",
              initiated_by: Events.actor(:user, "operator"),
              correlation_id: correlation_id
            )
          )

        %{config | causation_id: event.event_id, correlation_id: correlation_id}
      else
        config
      end

    messages =
      case SystemPrompt.resolve(opts,
             cwd: config.workspace.path,
             max_turns: config.max_turns,
             exclude_tools: config.exclude_tools
           ) do
        nil ->
          [%{"role" => "user", "content" => prompt}]

        system ->
          [%{"role" => "system", "content" => system}, %{"role" => "user", "content" => prompt}]
      end

    execute_turn(session_id, messages, config, 1)
  end

  @doc """
  Runs one **continuation turn** over full message history.

  `messages` is the verbatim OpenAI-dialect message list — including the
  system message resolved on the first turn (never re-resolved here) and
  ending with the user message this turn answers. This is the shape the
  Phase 4 runner contract inherits: "continue with next user message" is
  exactly `run_turn(history ++ [user_message], opts)`.

  Options are those of `run/2` minus `:system` (ignored), plus:

    * `:turn` — the 1-based turn number, stamped on `turn.started`,
      `turn.completed`, and every `llm.*` payload (default: 1)

  Emits `turn.started` … `turn.completed` (no `session.started`, no
  `session.ended`). Returns the same shapes as `run/2`.
  """
  @spec run_turn([map()], keyword()) ::
          {:ok, map()} | {:error, term()} | {:error, term(), LoopContinuation.t()}
  def run_turn(messages, opts \\ []) when is_list(messages) do
    session_id = Keyword.get_lazy(opts, :session_id, &Stateagent.Agent.generate_session_id/0)
    execute_turn(session_id, messages, build_config(opts), Keyword.get(opts, :turn, 1))
  end

  @doc """
  Continues a turn paused by the round-budget guard without adding a user
  message or opening a new turn. `additional_rounds` is added to the prior
  cumulative budget; round numbering and usage continue from the pause.
  """
  @spec extend_turn(LoopContinuation.t(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:error, term(), LoopContinuation.t()}
  def extend_turn(%LoopContinuation{} = continuation, additional_rounds, opts \\ [])
      when is_integer(additional_rounds) and additional_rounds > 0 do
    session_id = Keyword.get_lazy(opts, :session_id, &Stateagent.Agent.generate_session_id/0)
    max_turns = continuation.max_turns + additional_rounds
    config = opts |> Keyword.put(:max_turns, max_turns) |> build_config()

    # The paused turn's boundary accumulator is newer than any initial value
    # the caller passes, so it wins when present.
    config =
      case continuation.round_boundary_acc do
        nil -> config
        acc -> %{config | round_boundary_acc: acc}
      end

    loop(
      session_id,
      continuation.messages,
      config,
      continuation.turn,
      continuation.next_round,
      continuation.usage,
      config.causation_id,
      continuation.recorded
    )
  end

  defp build_config(opts) do
    workspace = Keyword.fetch!(opts, :workspace)
    %Workspace{} = workspace
    orchestration_pattern = Keyword.get(opts, :orchestration_pattern, :autonomous_delegator)

    delegation_limits =
      OrchestrationMode.delegation_limits(
        orchestration_pattern,
        Keyword.get(opts, :delegation_limits, %{}),
        Keyword.get(opts, :pipeline_stage_count)
      )

    %{
      workspace: workspace,
      model: Keyword.get(opts, :model, ChatCompletions.default_model()),
      max_tokens: Keyword.get(opts, :max_tokens, ChatCompletions.default_max_tokens()),
      max_turns: Keyword.get(opts, :max_turns, @default_max_turns),
      stream: Keyword.get(opts, :stream, Application.get_env(:stateagent, :llm_stream, true)),
      on_permission: Keyword.get(opts, :on_permission),
      emit_session_started: Keyword.get(opts, :emit_session_started, true),
      emit_permission_decision: Keyword.get(opts, :emit_permission_decision, true),
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id),
      runner_id: Keyword.get(opts, :runner_id, "native"),
      delegation_profiles: Keyword.get(opts, :delegation_profiles, []),
      delegation_preferences: Keyword.get(opts, :delegation_preferences, []),
      delegation_models: Keyword.get(opts, :delegation_models, %{}),
      delegation_capability_evidence: Keyword.get(opts, :delegation_capability_evidence),
      delegation_limits: delegation_limits,
      orchestration_pattern: orchestration_pattern,
      persona_snapshot: Keyword.get(opts, :persona_snapshot),
      round_boundary: Keyword.get(opts, :round_boundary),
      round_boundary_acc: Keyword.get(opts, :round_boundary_acc),
      exclude_tools: excluded_tools(opts)
    }
  end

  @doc """
  The tools a loop with these `opts` does not offer: `:exclude_tools` plus
  those the persona allowlist leaves out. An empty allowlist means no limit.
  """
  @spec excluded_tools(keyword()) :: [String.t()]
  def excluded_tools(opts) do
    excluded = Keyword.get(opts, :exclude_tools, [])

    case Keyword.get(opts, :persona_snapshot) do
      %{"tool_allowlist" => [_ | _] = allowed} -> Enum.uniq(excluded ++ Tools.names(allowed))
      _no_limit -> excluded
    end
  end

  defp execute_turn(session_id, messages, config, turn) do
    {:ok, event} =
      Events.emit(
        session_id,
        "turn.started",
        %{"turn" => turn},
        event_opts(config, :runner, config.runner_id, causation_id: config.causation_id)
      )

    loop(session_id, messages, config, turn, 1, %{input: 0, output: 0}, event.event_id, 0)
  end

  # Round budget exhausted: preserve the complete state after the last tool
  # result and pause for an explicit operator extension. This is not a terminal
  # error and does not close the turn.
  defp loop(
         session_id,
         messages,
         %{max_turns: max_turns} = config,
         turn,
         round,
         usage,
         cause_id,
         recorded
       )
       when round > max_turns do
    {:ok, _paused} =
      Events.emit(
        session_id,
        "turn.paused",
        %{
          "reason" => "max_turns_exceeded",
          "max_turns" => max_turns,
          "rounds_used" => round - 1,
          "extension_options" => [10, 25],
          "turn" => turn
        },
        event_opts(config, :runner, config.runner_id, causation_id: cause_id)
      )

    {:error, :max_turns_exceeded,
     %LoopContinuation{
       messages: messages,
       turn: turn,
       next_round: round,
       usage: usage,
       max_turns: max_turns,
       recorded: recorded,
       round_boundary_acc: config.round_boundary_acc
     }}
  end

  defp loop(session_id, messages, config, turn, round, usage, cause_id, recorded) do
    body = request_body(messages, config)

    {:ok, request_event} =
      Events.emit(
        session_id,
        "llm.request",
        request_payload(body, messages, recorded, turn, round),
        event_opts(config, :runner, config.runner_id,
          causation_id: cause_id,
          executor: Events.actor(:agent, "model")
        )
      )

    start = System.monotonic_time()

    {result, _attempts} =
      chat_completion_with_retries(session_id, body, config, turn, round, request_event.event_id)

    duration = System.monotonic_time() - start
    :telemetry.execute([:stateagent, :llm, :request], %{duration: duration}, %{})

    case result do
      {:ok, response} ->
        {:ok, response_event} =
          Events.emit(
            session_id,
            "llm.response",
            %{
              "raw" => response,
              "turn" => turn,
              "round" => round
            },
            event_opts(config, :agent, "model",
              causation_id: request_event.event_id,
              executor: Events.actor(:runner, config.runner_id)
            )
          )

        usage = accumulate_usage(usage, response)

        handle_response(
          session_id,
          messages,
          response,
          config,
          turn,
          round,
          usage,
          response_event.event_id,
          length(messages)
        )

      {:error, reason} ->
        Events.emit(
          session_id,
          "error",
          %{
            "stage" => "llm.request",
            "turn" => turn,
            "round" => round,
            "reason" => error_payload(reason)
          },
          event_opts(config, :runner, config.runner_id, causation_id: request_event.event_id)
        )

        {:error, reason}
    end
  end

  # The llm.request payload. Each turn's first round (and every new turn)
  # records the full history verbatim; follow-up rounds of the same turn
  # record only the messages appended since the previous request, marked by
  # `history_truncated` — full histories every round would make the log
  # quadratic in the number of rounds. `Sessions.reconstructed_messages/2`
  # stitches full histories and deltas back into the exact wire list.
  defp request_payload(body, _messages, recorded, turn, round) when recorded <= 0 do
    %{"raw" => body, "turn" => turn, "round" => round}
  end

  defp request_payload(body, messages, recorded, turn, round) do
    %{
      "raw" => %{body | "messages" => Enum.drop(messages, recorded)},
      "turn" => turn,
      "round" => round,
      "history_truncated" => %{
        "omitted_messages" => recorded,
        "recorded_messages" => length(messages) - recorded
      }
    }
  end

  # One LLM round-trip with bounded retry for transient API errors (429,
  # 5xx, transport). Each retry is emitted as an `llm.retry` event so the
  # whole backoff trail stays on the spine; the llm.request/
  # llm.response pair remains one wire round per event pair. A streaming
  # attempt that already delivered `llm.token` chunks is never retried —
  # the provider's partial stream cannot be rewound without duplicating
  # token events, so mid-stream failures stay fatal as before.
  defp chat_completion_with_retries(session_id, body, config, turn, round, request_id) do
    do_chat_completion_with_retries(session_id, body, config, turn, round, request_id, 0)
  end

  defp do_chat_completion_with_retries(session_id, body, config, turn, round, request_id, attempt) do
    {result, delivered?} = chat_completion(session_id, body, config, turn, round, request_id)

    if transient_llm_error?(result) and not delivered? and attempt < max_llm_retries() do
      delay = llm_retry_delay(attempt)

      {:ok, _retry_event} =
        Events.emit(
          session_id,
          "llm.retry",
          %{
            "turn" => turn,
            "round" => round,
            "attempt" => attempt + 1,
            "delay_ms" => delay,
            "reason" => error_payload(elem(result, 1))
          },
          event_opts(config, :runner, config.runner_id, causation_id: request_id)
        )

      Process.sleep(delay)

      do_chat_completion_with_retries(
        session_id,
        body,
        config,
        turn,
        round,
        request_id,
        attempt + 1
      )
    else
      {result, attempt}
    end
  end

  # Both modes return {result, delivered?}: `delivered?` is true when the
  # streaming path already handed delta chunks to the spine, making a
  # retry unsafe.
  defp chat_completion(session_id, body, %{stream: true} = config, turn, round, request_id) do
    delivered = :counters.new(1, [:atomics])

    result =
      ChatCompletions.stream_chat_completion(body, fn chunk ->
        :counters.put(delivered, 1, 1)

        # Deltas broadcast per chunk; persistence batched (TokenBuffer) —
        # each delta still lands verbatim with its stable event_id.
        Events.emit_token(
          session_id,
          "llm.token",
          %{
            "raw" => chunk,
            "turn" => turn,
            "round" => round
          },
          event_opts(config, :agent, "model",
            causation_id: request_id,
            executor: Events.actor(:runner, config.runner_id)
          )
        )
      end)

    {validate_result(result), :counters.get(delivered, 1) == 1}
  end

  defp chat_completion(_session_id, body, _config, _turn, _round, _request_id) do
    {body |> ChatCompletions.create_chat_completion() |> validate_result(), false}
  end

  # A response that can't be used fails the round like any other API error,
  # before it reaches the event log or the message history.
  defp validate_result({:ok, response}) do
    with :ok <- ChatCompletions.validate_response(response), do: {:ok, response}
  end

  defp validate_result(error), do: error

  @transient_llm_statuses [408, 429, 500, 502, 503, 504]

  defp transient_llm_error?({:error, {:api_error, status, _}})
       when status in @transient_llm_statuses,
       do: true

  # Mid-stream errors already delivered data to the spine; never rewind.
  defp transient_llm_error?({:error, {:stream_error, _}}), do: false

  defp transient_llm_error?({:error, %Req.TransportError{reason: reason}})
       when reason in [:timeout, :econnrefused, :closed],
       do: true

  defp transient_llm_error?({:error, %Req.HTTPError{reason: reason}})
       when reason in [:unprocessed, :pool_not_available],
       do: true

  defp transient_llm_error?(_result), do: false

  @default_llm_retries 2
  @default_llm_retry_base_ms 1_000
  @max_llm_retry_delay_ms 10_000

  defp max_llm_retries,
    do: Application.get_env(:stateagent, :llm_max_retries, @default_llm_retries)

  # Exponential backoff with jitter (same shape as Req's), capped. The
  # `:llm_retry_delay_ms` app env pins a fixed delay — the test knob.
  defp llm_retry_delay(attempt) do
    case Application.get_env(:stateagent, :llm_retry_delay_ms) do
      delay when is_integer(delay) and delay >= 0 ->
        delay

      _ ->
        min(
          trunc(
            @default_llm_retry_base_ms * Integer.pow(2, attempt) * (1 - 0.1 * :rand.uniform())
          ),
          @max_llm_retry_delay_ms
        )
    end
  end

  defp handle_response(
         session_id,
         messages,
         response,
         config,
         turn,
         round,
         usage,
         response_id,
         recorded
       ) do
    choice = response["choices"] |> List.wrap() |> List.first() || %{}
    finish_reason = choice["finish_reason"]
    assistant_message = choice["message"] || %{}

    case {finish_reason, assistant_message["tool_calls"]} do
      {"tool_calls", tool_calls} when is_list(tool_calls) and tool_calls != [] ->
        results = Enum.map(tool_calls, &execute_tool(session_id, &1, config, response_id))
        tool_messages = Enum.map(results, &elem(&1, 0))
        next_cause = results |> List.last() |> elem(1)
        messages = messages ++ [assistant_message | tool_messages]

        {messages, next_cause, recorded, config} =
          round_boundary(session_id, messages, config, turn, round + 1, next_cause, recorded)

        loop(session_id, messages, config, turn, round + 1, usage, next_cause, recorded)

      _ ->
        finish(
          session_id,
          messages,
          assistant_message,
          finish_reason,
          turn,
          round,
          usage,
          config,
          response_id
        )
    end
  end

  defp finish(
         session_id,
         messages,
         assistant_message,
         finish_reason,
         turn,
         round,
         usage,
         config,
         response_id
       ) do
    final_text = assistant_message["content"] || ""
    # A turn only ends on a response whose tool calls, if any, did not run:
    # they were cut off, or came with a finish reason other than "tool_calls".
    # Without results they would make the next request invalid. The restored
    # histories in `Sessions` and `ContextState` drop them too.
    messages = messages ++ [Sessions.drop_tool_calls(assistant_message)]

    emit_turn_completed(
      session_id,
      turn,
      finish_reason,
      final_text,
      usage,
      round,
      config,
      response_id
    )

    {:ok,
     %{
       session_id: session_id,
       messages: messages,
       final_text: final_text,
       stop_reason: finish_reason,
       turn: turn
     }
     |> put_round_boundary_acc(config)}
  end

  defp put_round_boundary_acc(result, %{round_boundary: nil}), do: result

  defp put_round_boundary_acc(result, config),
    do: Map.put(result, :round_boundary_acc, config.round_boundary_acc)

  # The round boundary: every tool call of the round has its result, and the
  # next request is not built yet. A `:round_boundary` hook may replace the
  # message list here (mid-turn context integration). A replaced list is not
  # a delta of the previous request, so the next `llm.request` records it in
  # full (`recorded` resets to 0) and is caused by the hook's event.
  defp round_boundary(_session_id, messages, %{round_boundary: nil} = config, _, _, cause, rec),
    do: {messages, cause, rec, config}

  defp round_boundary(session_id, messages, config, turn, next_round, cause_id, recorded) do
    boundary = %{
      session_id: session_id,
      turn: turn,
      next_round: next_round,
      messages: messages,
      cause_id: cause_id,
      correlation_id: config.correlation_id,
      model: config.model
    }

    case config.round_boundary.(boundary, config.round_boundary_acc) do
      {:cont, acc} ->
        {messages, cause_id, recorded, %{config | round_boundary_acc: acc}}

      {:replace, new_messages, new_cause_id, acc} when is_list(new_messages) ->
        {new_messages, new_cause_id, 0, %{config | round_boundary_acc: acc}}
    end
  end

  defp emit_turn_completed(
         session_id,
         turn,
         stop_reason,
         final_text,
         usage,
         rounds,
         config,
         cause_id
       ) do
    Events.emit(
      session_id,
      "turn.completed",
      %{
        "turn" => turn,
        "stop_reason" => stop_reason,
        "final_text" => final_text,
        "usage" => %{
          "input_tokens" => usage.input,
          "output_tokens" => usage.output,
          "rounds" => rounds
        }
      },
      event_opts(config, :runner, config.runner_id, causation_id: cause_id)
    )
  end

  defp accumulate_usage(usage, response) do
    response_usage = response["usage"] || %{}

    %{
      input: usage.input + (response_usage["prompt_tokens"] || 0),
      output: usage.output + (response_usage["completion_tokens"] || 0)
    }
  end

  defp execute_tool(session_id, %{"id" => id} = tool_call, config, response_id) do
    function = if is_map(tool_call["function"]), do: tool_call["function"], else: %{}
    name = if is_binary(function["name"]), do: function["name"], else: "(missing name)"

    {content, is_error, execution_cause, result_provenance} =
      case decode_arguments(function["arguments"]) do
        {:ok, input} ->
          {:ok, call} =
            Events.emit(
              session_id,
              "tool.call",
              %{"id" => id, "name" => name, "input" => input},
              event_opts(config, :agent, "model", causation_id: response_id)
            )

          run_tool(session_id, id, name, input, config, call.event_id)

        {:error, message} ->
          {:ok, call} =
            Events.emit(
              session_id,
              "tool.call",
              %{
                "id" => id,
                "name" => name,
                "input" => function["arguments"]
              },
              event_opts(config, :agent, "model", causation_id: response_id)
            )

          {:ok, error} =
            Events.emit(
              session_id,
              "error",
              %{
                "stage" => "tool.call",
                "reason" => "invalid_arguments",
                "tool" => name,
                "tool_use_id" => id,
                "detail" => message
              },
              event_opts(config, :runner, config.runner_id, causation_id: call.event_id)
            )

          {message, true, error.event_id,
           Events.provenance(:runner, config.runner_id,
             initiated_by: Events.actor(:agent, "model"),
             runner: Events.actor(:runner, config.runner_id)
           )}
      end

    # Command output and file names can hold any bytes; events and requests
    # are JSON and can't.
    content = valid_text(content)

    {:ok, result} =
      Events.emit(
        session_id,
        "tool.result",
        Redaction.event_payload(
          "tool.result",
          %{
            "tool_use_id" => id,
            "name" => name,
            "content" => content,
            "is_error" => is_error
          }
        ),
        causation_id: execution_cause,
        correlation_id: config.correlation_id,
        provenance: result_provenance
      )

    {%{"role" => "tool", "tool_call_id" => id, "content" => content}, result.event_id}
  end

  defp valid_text(content) do
    if String.valid?(content),
      do: content,
      else:
        content
        |> String.chunk(:valid)
        |> Enum.map_join(&if(String.valid?(&1), do: &1, else: "\uFFFD"))
  end

  # A tool this loop excludes is not offered, so a call to it is refused like
  # an unknown one.
  defp offered_tool(name, config) do
    if name in config.exclude_tools, do: :error, else: Tools.fetch(name)
  end

  defp run_tool(session_id, id, name, input, config, call_id) do
    case offered_tool(name, config) do
      {:ok, module} ->
        case authorize(session_id, id, name, input, module, config, call_id) do
          {:allow, cause, _decision_actor} ->
            case execute(session_id, module, name, input, config.workspace, config) do
              {:ok, content} ->
                {content, false, cause, tool_provenance(name, config)}

              {:error, content} ->
                {content, true, cause, tool_provenance(name, config)}

              {:crashed, reason} ->
                synthetic_tool_result(
                  session_id,
                  id,
                  name,
                  config,
                  call_id,
                  "tool_crashed",
                  crash_detail(reason)
                )

              {:timed_out, timeout_ms} ->
                synthetic_tool_result(
                  session_id,
                  id,
                  name,
                  config,
                  call_id,
                  "tool_timeout",
                  "exceeded #{timeout_ms}ms and was terminated"
                )
            end

          {:deny, cause, decision_actor} ->
            {denial(decision_actor), true, cause,
             Events.provenance(:harness, "synthetic_tool_result",
               initiated_by: decision_actor,
               runner: Events.actor(:runner, config.runner_id)
             )}
        end

      :error ->
        {:ok, error} =
          Events.emit(
            session_id,
            "error",
            %{
              "stage" => "tool.call",
              "reason" => "unknown_tool",
              "tool" => name,
              "tool_use_id" => id
            },
            event_opts(config, :runner, config.runner_id, causation_id: call_id)
          )

        {"Unknown tool: #{name}", true, error.event_id,
         Events.provenance(:runner, config.runner_id,
           initiated_by: Events.actor(:agent, "model"),
           runner: Events.actor(:runner, config.runner_id)
         )}
    end
  end

  # Tells the model who refused, so it doesn't take a timeout for a "no".
  defp denial(%{"type" => "operator"}), do: "permission denied by operator"

  defp denial(%{"id" => "permission_timeout"}),
    do: "permission denied: the operator did not answer in time"

  defp denial(%{"id" => "no_gate_policy"}),
    do: "permission denied: this session has no way to approve tool calls"

  defp denial(_actor), do: "permission denied"

  # The permission gate. The decision trail lives on the event spine like
  # everything else: a pending permission.check, then a second one carrying
  # the decision. The *gate* owns emitting the pending event (so it can
  # order the emission after registering the check as decidable — otherwise
  # an operator reacting to the event could decide before the gate is ready
  # to accept it). The gate also emits the decision event before returning in
  # harness mode; without a gate function, the standalone policy (deny unless
  # the caller passed `:allow`) emits both events here.
  # `on_permission` may block for as long as the gate (Session + Observatory
  # operator) takes to decide.
  defp authorize(session_id, id, name, input, module, config, call_id) do
    if module.requires_approval?() do
      request = %{
        session_id: session_id,
        tool_use_id: id,
        name: name,
        input: input,
        causation_id: call_id,
        correlation_id: config.correlation_id
      }

      decision =
        case config.on_permission do
          nil ->
            decide_by_policy(request, config, :deny, "denied", "no_gate_policy")

          :allow ->
            decide_by_policy(request, config, :allow, "allowed", "auto_allow_policy")

          gate ->
            case gate.(request) do
              {decision, event_id, decision_actor} ->
                {decision, event_id, decision_actor}

              {decision, event_id} ->
                {decision, event_id, Events.actor(:harness, "approval_gate")}

              decision ->
                {decision, call_id, Events.actor(:harness, "approval_gate")}
            end
        end

      decision
    else
      {:allow, call_id, Events.actor(:agent, "model")}
    end
  end

  defp decide_by_policy(request, config, decision, status, policy) do
    {:ok, pending} =
      Events.emit(
        request.session_id,
        "permission.check",
        pending_payload(request),
        event_opts(config, :harness, "approval_gate", causation_id: request.causation_id)
      )

    {:ok, decided} =
      Events.emit(
        request.session_id,
        "permission.check",
        Map.put(pending_payload(request), "status", status),
        event_opts(config, :harness, policy, causation_id: pending.event_id)
      )

    {decision, decided.event_id, Events.actor(:harness, policy)}
  end

  @doc """
  The `"status" => "pending"` permission.check payload for a permission
  request map. Gate implementations (`Stateagent.Agent.Session`, custom
  `:on_permission` funs) emit this once the check is ready to be decided.
  """
  @spec pending_payload(map()) :: map()
  def pending_payload(request) do
    %{
      "tool_use_id" => request.tool_use_id,
      "name" => request.name,
      "input" => request.input,
      "status" => "pending"
    }
  end

  # Tool execution is unlinked and bounded: a raising or hung tool must
  # never take down (or permanently block) the turn. `async_nolink` keeps
  # the loop alive; `Task.yield(timeout) || Task.shutdown(:brutal_kill)`
  # bounds it. Crash and timeout both convert into a synthetic `is_error`
  # tool result (plus an `error` event on the spine) the model can react
  # to. A short pre-kill drain lets a task that is mid-spine-write reach a
  # safe point — killing a pooled-connection client mid-call would discard
  # the connection. The kill only reaches the BEAM task, so on a timeout
  # `Cancel.stop_task/4` also stops the OS work the tool registered, and
  # `Cancel.stop_with_owner/4` does the same if the turn itself dies.
  @tool_task_drain_ms 100
  @default_tool_timeout_ms 600_000
  @default_cancel_grace_ms 2_000

  defp execute(session_id, module, name, input, workspace, config) do
    start = System.monotonic_time()
    timeout = tool_timeout_ms()
    grace = Application.get_env(:stateagent, :cancel_grace_ms, @default_cancel_grace_ms)
    turn = self()

    task =
      Stateagent.ToolTaskSupervisor
      |> Task.Supervisor.async_nolink(fn ->
        :ok = Cancel.stop_with_owner(session_id, turn, @tool_task_drain_ms, grace)

        module.run(input,
          session_id: session_id,
          workspace: workspace,
          delegation_profiles: config.delegation_profiles,
          delegation_preferences: config.delegation_preferences,
          delegation_models: config.delegation_models,
          delegation_capability_evidence: config.delegation_capability_evidence,
          delegation_limits: config.delegation_limits,
          orchestration_pattern: config.orchestration_pattern,
          persona_snapshot: config.persona_snapshot,
          tool_name: name
        )
      end)

    outcome =
      case Task.yield(task, timeout) do
        {:ok, result} ->
          {:done, result}

        {:exit, reason} ->
          {:crashed, reason}

        nil ->
          :ok = Cancel.stop_task(session_id, task.pid, @tool_task_drain_ms, grace)
          _ = Task.shutdown(task, :brutal_kill)
          {:timed_out, timeout}
      end

    duration = System.monotonic_time() - start
    :telemetry.execute([:stateagent, :tool, :execution], %{duration: duration}, %{tool: name})

    case outcome do
      {:done, {:ok, content}} -> {:ok, content}
      {:done, {:error, content}} -> {:error, content}
      {:crashed, reason} -> {:crashed, reason}
      {:timed_out, timeout} -> {:timed_out, timeout}
    end
  end

  defp tool_timeout_ms,
    do: Application.get_env(:stateagent, :tool_timeout_ms, @default_tool_timeout_ms)

  defp crash_detail({%{__exception__: true} = exception, _stacktrace}), do: inspect(exception)
  defp crash_detail(reason), do: inspect(reason, limit: 10)

  # The model-facing synthetic error result, with the failure recorded on
  # the spine as an `error` event caused by the tool.call.
  defp synthetic_tool_result(session_id, id, name, config, call_id, reason, detail) do
    {:ok, error} =
      Events.emit(
        session_id,
        "error",
        %{
          "stage" => "tool.call",
          "reason" => reason,
          "tool" => name,
          "tool_use_id" => id,
          "detail" => detail
        },
        event_opts(config, :harness, "tool_supervisor", causation_id: call_id)
      )

    {"Tool #{name} failed (#{reason}): #{detail}", true, error.event_id,
     Events.provenance(:harness, "synthetic_tool_result",
       initiated_by: Events.actor(:harness, "tool_supervisor"),
       runner: Events.actor(:runner, config.runner_id)
     )}
  end

  defp tool_provenance(name, config),
    do:
      Events.provenance(:tool, name,
        initiated_by: Events.actor(:agent, "model"),
        executor: Events.actor(:os, name),
        runner: Events.actor(:runner, config.runner_id)
      )

  defp event_opts(config, actor_type, actor_id, opts) do
    opts = Keyword.put_new(opts, :correlation_id, config.correlation_id)
    {event_opts, provenance_opts} = Keyword.split(opts, [:causation_id, :correlation_id])

    provenance_opts =
      Keyword.put_new(
        provenance_opts,
        :runner,
        Events.actor(:runner, config.runner_id)
      )

    Keyword.put(event_opts, :provenance, Events.provenance(actor_type, actor_id, provenance_opts))
  end

  # OpenAI-dialect `function.arguments` is a JSON-encoded *string*. Some
  # models send "" for zero-argument tools; treat that as an empty map.
  defp decode_arguments(arguments) when arguments in [nil, ""], do: {:ok, %{}}

  defp decode_arguments(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, input} when is_map(input) -> {:ok, input}
      {:ok, other} -> {:error, "tool arguments must be a JSON object, got: #{inspect(other)}"}
      {:error, _} -> {:error, "could not decode tool arguments as JSON: #{arguments}"}
    end
  end

  defp decode_arguments(arguments) when is_map(arguments), do: {:ok, arguments}

  defp decode_arguments(arguments),
    do: {:error, "tool arguments must be a JSON object, got: #{inspect(arguments)}"}

  defp request_body(messages, config) do
    %{
      "model" => config.model,
      "max_tokens" => config.max_tokens,
      "messages" => messages
    }
    |> put_tools(Tools.definitions(config.exclude_tools))
    |> maybe_stream(config)
  end

  # Providers reject an empty `tools` list, so a turn without tools omits it.
  defp put_tools(body, []), do: body

  defp put_tools(body, definitions),
    do: Map.put(body, "tools", Enum.map(definitions, &openai_tool/1))

  # Streaming is a wire-request property: it travels in the verbatim body
  # so the llm.request raw shows exactly what was sent. stream_options
  # asks for the usage in the final chunk (honored by Fireworks; providers
  # that ignore it simply leave usage out of the assembled response).
  defp maybe_stream(body, %{stream: true}) do
    Map.merge(body, %{
      "stream" => true,
      "stream_options" => %{"include_usage" => true}
    })
  end

  defp maybe_stream(body, _config), do: body

  defp openai_tool(definition) do
    %{
      "type" => "function",
      "function" => %{
        "name" => definition["name"],
        "description" => definition["description"],
        "parameters" => definition["input_schema"]
      }
    }
  end

  defp error_payload({:api_error, status, body}),
    do: %{"kind" => "api_error", "status" => status, "body" => body}

  defp error_payload({:stream_error, error}),
    do: %{"kind" => "stream_error", "error" => error}

  defp error_payload({:protocol_error, detail}),
    do: %{"kind" => "protocol_error", "detail" => detail}

  defp error_payload(:missing_api_key), do: %{"kind" => "missing_api_key"}

  defp error_payload(other), do: %{"kind" => "transport_error", "detail" => inspect(other)}
end
