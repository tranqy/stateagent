defmodule Stateagent.Agent.Session do
  @moduledoc """
  One conversational agent session as a supervised GenServer.

  The session owns the **message history across turns**; each turn is
  executed through the `Stateagent.Runner` contract (`run/2` for the first turn,
  `run_turn/2` with full history for every later one) in a monitored task
  (`Task.Supervisor.async_nolink/2` under `Stateagent.ToolTaskSupervisor`),
  so the GenServer itself never blocks on the LLM and stays responsive to
  commands addressed via the `Stateagent.AgentRegistry`
  (`{:via, Registry, ...}` on the session id).

  After a turn completes the session keeps the returned messages and goes
  **idle**; `send_message/2` appends the next user message (emitting
  `message.user`), starts the next turn, and rejects with `{:error, :busy}`
  while a turn is running. The session stays prompt-agnostic: system-prompt
  resolution happens only inside `Loop.run/2` on the first turn.

  ## Permission gate

  The session injects an `:on_permission` callback into the loop. When the
  loop hits an approval-requiring tool, the callback makes a
  `GenServer.call(session, {:await_permission, request}, :infinity)`. The
  session registers the check as decidable and only *then* emits the
  pending `permission.check` event (emitting after registering means anyone
  reacting to the event — an operator in the Observatory, a test — can
  immediately `decide/3` without racing the registration). The call parks
  the loop task until either:

    * `decide/3` resolves it (`:allow` / `:deny`) — e.g. from the
      Observatory approval card. It names the check by the `event_id` of its
      pending event, not by the provider's `tool_use_id`: models reuse
      those, and a decision about one command must not settle another. Or
    * the decision timeout fires (`:permission_timeout` option, default
      5 minutes) — resolved as `:deny`.

  The session emits the second `permission.check` with the operator or timeout
  decision before returning it to the runner, so the whole trail lives on the
  event spine with the correct decision actor.

  ## Cancel sequence

  `cancel/1` is two-phase, because `Task.shutdown(task, :brutal_kill)` only
  reaches BEAM processes — the OS-level work underneath a turn (the bash
  tool's shell process tree today; a Phase 4 runner's Port child later)
  survives it and keeps running/billing. The session therefore runs the
  graceful-cancel hooks (`Stateagent.Cancel`) around the brutal kill:

      tokens = Cancel.stop_session(session_id)   # SIGTERM every registered tree
      Task.shutdown(task, :brutal_kill)          # the fallback, unchanged
      Cancel.reap(tokens, cancel_grace)          # bounded wait, then SIGKILL

  The ordering matters both ways: handles must snapshot their trees while
  the roots still live (once a root dies, orphans re-parent to pid 1 and a
  walk from the root can no longer find them), and the brutal kill must
  land before the grace wait so the loop cannot act on its dying tool and
  start another LLM round mid-cancel. The grace window (`:cancel_grace_ms`
  option, default 2s — the ONLY time a cancel can take) bounds the
  graceful phase; whatever ignores SIGTERM is SIGKILL'd, so a hung hook
  can never block a cancel. `session.ended` with
  `"reason" => "cancelled"` remains the single cancel marker: no extra
  events for the graceful phase.

  ## Lifecycle decision matrix

  | What happened                              | Events                                            | Session process |
  |--------------------------------------------|---------------------------------------------------|-----------------|
  | turn completed (`{:ok, _}`)                | `turn.completed` (loop)                           | stays, idle     |
  | turn hits round budget                     | `turn.paused` (loop)                         | stays, paused with complete continuation state |
  | operator extends paused turn               | `turn.extended` (harness), then runner events | resumes the same turn and round numbering |
  | unrecoverable turn error (api_error, missing key, transport) | trailing `error` (loop), NO `session.ended` | stops |
  | loop task crashed                          | trailing `error` `"reason" => "loop_crashed"`, NO `session.ended` | stops |
  | `cancel/1` (any time)                      | `session.ended` `"reason" => "cancelled"`         | stops           |
  | `close/1` (idle only; `:busy` while running) | `session.ended` `"reason" => "closed"`          | stops           |
  | idle timeout (`:stateagent, :session_idle_timeout_ms`, default 30 min) | `session.ended` `"reason" => "idle_timeout"` | stops |

  So `session.ended` means "the session will accept no further messages,
  by decision" (close/cancel/idle timeout/unusable first turn), while a
  trailing `error` with no `session.ended` means it died. The Observatory
  treats both as terminal; a dead-but-idle-looking log renders as stale.

  Sessions are `:temporary`: once stopped, the event log is the record.
  A dead session can be resurrected under the same id via
  `Stateagent.Agent.resume_session/2`, which rebuilds messages from the
  verbatim `llm.request`/`llm.response` raws and starts the process in the
  idle state (emitting `session.started` with `"resumed" => true`).
  """

  use GenServer, restart: :temporary

  alias Stateagent.Agent.SessionStart
  alias Stateagent.Cancel
  alias Stateagent.Events
  alias Stateagent.ProcessLedger
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Workspaces.Workspace

  @registry Stateagent.AgentRegistry
  @task_supervisor Stateagent.ToolTaskSupervisor
  @default_permission_timeout_ms 5 * 60_000
  @default_idle_timeout_ms 30 * 60_000
  @default_cancel_grace_ms 2_000
  @default_turn_deadline_ms 60 * 60_000
  @cancel_task_drain_ms 100
  @max_idle_waiters 256
  @extension_options [10, 25]

  ## Client API

  @doc """
  Starts a session. `start` is `{:prompt, prompt}` for a fresh session
  (first turn runs immediately) or `{:resume, messages, turns_so_far}` for
  a resurrected one (starts idle, awaiting `send_message/2`).
  """
  def start_link(
        {session_id, start, %Workspace{} = workspace, workspace_event_id,
         %SelectionPolicy{} = selection_policy, opts}
      ) do
    GenServer.start_link(
      __MODULE__,
      {session_id, start, workspace, workspace_event_id, selection_policy, opts},
      name: via(session_id)
    )
  end

  @doc "The `:via` tuple registering/addressing a session by id."
  def via(session_id), do: {:via, Registry, {@registry, session_id}}

  @doc "The pid of a running session, or `nil`."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(session_id) do
    # `Registry.lookup/2` can still return a process that has just exited.
    case Registry.whereis_name({@registry, session_id}) do
      :undefined -> nil
      pid -> pid
    end
  end

  @doc "Whether the session process is currently alive."
  @spec alive?(String.t()) :: boolean()
  def alive?(session_id), do: whereis(session_id) != nil

  @doc """
  Sends the next user message to an idle session: appends it to the
  history, emits `message.user`, and starts the next turn.

  Returns `:ok`, `{:error, :busy}` while a turn is running,
  `{:error, :turn_paused}` when the current turn needs a round extension,
  or `{:error, :not_found}` if the session is not running.
  """
  @spec send_message(String.t(), String.t()) ::
          :ok | {:error, :busy | :turn_paused | :not_found}
  def send_message(session_id, text) when is_binary(text) do
    call(session_id, {:send_message, text})
  end

  @doc """
  Extends a round-budget-paused turn by 10 or 25 additional LLM rounds.

  Returns `:ok`, `{:error, :busy | :not_paused | :unsupported | :not_found}`,
  or `{:error, :invalid_extension}` for values outside the offered choices.
  """
  @spec extend_turn(String.t(), integer()) ::
          :ok
          | {:error, :busy | :not_paused | :unsupported | :not_found | :invalid_extension}
  def extend_turn(session_id, additional_rounds) when additional_rounds in @extension_options do
    call(session_id, {:extend_turn, additional_rounds})
  end

  def extend_turn(_session_id, _additional_rounds), do: {:error, :invalid_extension}

  @doc """
  Closes an idle or round-budget-paused session: emits `session.ended` with
  `"reason" => "closed"` and terminates the process. The event log remains
  the full record.

  Returns `:ok`, `{:error, :busy}` while a turn is running (use `cancel/1`
  to stop a running turn), or `{:error, :not_found}`.
  """
  @spec close(String.t()) :: :ok | {:error, :busy | :not_found}
  def close(session_id), do: call(session_id, :close)

  @doc """
  Resolves the pending permission check announced by the event `event_id`
  (the pending `permission.check`).

  Returns `:ok`, `{:error, :not_pending}` if that check is not waiting for a
  decision, or `{:error, :not_found}` if the session is not running.
  """
  @spec decide(String.t(), String.t(), :allow | :deny) ::
          :ok | {:error, :not_pending | :not_found}
  def decide(session_id, event_id, decision) when decision in [:allow, :deny] do
    call(session_id, {:decide, event_id, decision})
  end

  @doc """
  Cancels a session: gracefully signals any OS-level work registered for
  the session (`Stateagent.Cancel` handles — the bash tool's process tree
  today), brutal-kills the running turn task, reaps survivors within the
  bounded grace window (`:cancel_grace_ms`), emits `session.ended` with
  `"reason" => "cancelled"`, and terminates the session process. Works
  both mid-turn and while idle. See "Cancel sequence" in the moduledoc.

  Returns `:ok`, or `{:error, :not_found}` if the session is not running.
  """
  @spec cancel(String.t()) :: :ok | {:error, :not_found | :timeout}
  def cancel(session_id), do: call(session_id, :cancel)

  @doc """
  Waits until a live session has installed the continuation from its current
  turn and become semantically idle.

  Each request has its own deadline. The session monitors callers and bounds
  concurrent requests, while this wrapper monitors the session so unexpected
  termination is returned as data rather than exiting the caller.
  """
  @spec await_idle(GenServer.server(), non_neg_integer() | :infinity) ::
          :ok
          | {:error,
             :not_found
             | :timeout
             | :cancelled
             | :too_many_waiters
             | {:turn_failed, term()}
             | {:turn_crashed, term()}
             | {:session_terminated, term()}}
  def await_idle(server, timeout)
      when (is_integer(timeout) and timeout >= 0) or timeout == :infinity do
    case GenServer.whereis(server) do
      nil ->
        {:error, :not_found}

      pid ->
        request_ref = make_ref()
        session_monitor = Process.monitor(pid)
        send(pid, {:await_idle, self(), request_ref, timeout})

        receive do
          {:session_idle, ^request_ref, result} ->
            Process.demonitor(session_monitor, [:flush])
            result

          {:DOWN, ^session_monitor, :process, ^pid, reason} ->
            receive do
              {:session_idle, ^request_ref, result} -> result
            after
              0 -> {:error, {:session_terminated, reason}}
            end
        end
    end
  end

  # Every command runs under an explicit call budget sized to its worst
  # case, and a timeout is reported as data instead of crashing the caller
  # with an :exit. The session's handle_call(:cancel) can legitimately run
  # for the whole cancel-grace window (configurable) plus the kill/reap
  # steps, so its budget scales with the configured grace; the remaining
  # commands are fast event emissions or map operations.
  @command_call_timeout_ms 5_000
  @cancel_call_margin_ms 10_000

  defp call(session_id, request) do
    case whereis(session_id) do
      nil ->
        {:error, :not_found}

      pid ->
        try do
          GenServer.call(pid, request, call_budget(request))
        catch
          # The session finished between lookup and call.
          :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] ->
            {:error, :not_found}

          # The session is busy past this request's budget (e.g. a cancel
          # reaping a dying process tree): report it as data.
          :exit, {:timeout, _call} ->
            {:error, :timeout}
        end
    end
  end

  defp call_budget(:cancel),
    do:
      Application.get_env(:stateagent, :cancel_grace_ms, @default_cancel_grace_ms) +
        @cancel_call_margin_ms

  defp call_budget(_request), do: @command_call_timeout_ms

  ## Server callbacks

  @impl true
  def init({session_id, start, workspace, workspace_event_id, selection_policy, opts}) do
    {permission_timeout, opts} =
      Keyword.pop_lazy(opts, :permission_timeout, fn ->
        Application.get_env(:stateagent, :permission_timeout_ms, @default_permission_timeout_ms)
      end)

    {idle_timeout, opts} =
      Keyword.pop_lazy(opts, :idle_timeout, fn ->
        Application.get_env(:stateagent, :session_idle_timeout_ms, @default_idle_timeout_ms)
      end)

    {cancel_grace, opts} =
      Keyword.pop_lazy(opts, :cancel_grace_ms, fn ->
        Application.get_env(:stateagent, :cancel_grace_ms, @default_cancel_grace_ms)
      end)

    {turn_deadline_ms, opts} =
      Keyword.pop_lazy(opts, :turn_deadline_ms, fn ->
        Application.get_env(:stateagent, :turn_deadline_ms, @default_turn_deadline_ms)
      end)

    # Trapping exits guarantees `terminate/2` (and therefore the OS-level
    # cancel sequence) also runs on a supervisored :shutdown, which kills
    # non-trapping processes without calling terminate.
    Process.flag(:trap_exit, true)

    state = %{
      session_id: session_id,
      workspace: workspace,
      workspace_event_id: workspace_event_id,
      runner: selection_policy.runner,
      selection_policy: selection_policy,
      opts: opts,
      permission_timeout: permission_timeout,
      idle_timeout: idle_timeout,
      cancel_grace: cancel_grace,
      turn_deadline_ms: turn_deadline_ms,
      task: nil,
      pending: %{},
      runner_state: nil,
      paused_reason: nil,
      turn: 0,
      last_event_id: nil,
      idle_timer: nil,
      idle_waiters: %{},
      idle_waiter_monitors: %{}
    }

    case start do
      {:prompt, prompt} ->
        correlation_id = Ecto.UUID.generate()

        case emit_fresh_session_started(state, prompt, correlation_id) do
          {:ok, started} ->
            state = %{state | turn: 1, last_event_id: started.event_id}
            {:ok, state, {:continue, {:first_turn, prompt, correlation_id}}}

          {:error, reason} ->
            {:stop, {:session_started_emit_failed, reason}}
        end

      {:resume, messages, turns_so_far} ->
        {:ok, %{state | runner_state: messages, turn: turns_so_far}, {:continue, :resumed}}
    end
  end

  @impl true
  def handle_continue({:first_turn, prompt, correlation_id}, state) do
    loop_opts = loop_opts(state, state.last_event_id, correlation_id)

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        state.runner.first_turn(prompt, loop_opts)
      end)

    {:noreply, %{state | task: task}}
  end

  # Resurrected under the same id: mark the rebirth on the spine, then sit
  # idle until send_message/2 (or the idle timeout) does something. The
  # persona/pattern values are the ones restored from the original
  # session.started (Agent.restore_session_start) — never re-resolved.
  def handle_continue(:resumed, state) do
    {:ok, started} =
      Events.emit(
        state.session_id,
        "session.started",
        %{
          "resumed" => true,
          "message_count" => runner_state_size(state.runner_state),
          "turns_so_far" => state.turn,
          "runner_id" => state.selection_policy.runner_id,
          "context_strategy" => to_string(state.opts[:context_strategy] || :full_conversation),
          "context_recent_turns" => state.opts[:context_recent_turns],
          "selections" => SelectionPolicy.to_event_payload(state.selection_policy),
          "delegation_capabilities" => state.opts[:delegation_capability_evidence],
          "orchestration_pattern" => recorded_pattern(state.opts[:orchestration_pattern]),
          "persona" => state.opts[:persona_snapshot]
        },
        provenance_opts(:harness, "session",
          initiated_by: Events.actor(:operator, "operator"),
          causation_id: state.workspace_event_id
        )
      )

    {:noreply, arm_idle_timer(%{state | last_event_id: started.event_id})}
  end

  defp emit_fresh_session_started(state, prompt, correlation_id) do
    Events.emit(
      state.session_id,
      "session.started",
      %{
        "prompt" => prompt,
        "runner" => inspect(state.runner),
        "runner_id" => state.selection_policy.runner_id,
        "context_strategy" => to_string(state.opts[:context_strategy] || :full_conversation),
        "context_recent_turns" => state.opts[:context_recent_turns],
        "selections" => SelectionPolicy.to_event_payload(state.selection_policy),
        "delegation_capabilities" => state.opts[:delegation_capability_evidence],
        "orchestration_pattern" => recorded_pattern(state.opts[:orchestration_pattern]),
        "persona" => state.opts[:persona_snapshot]
      },
      provenance_opts(:harness, "session",
        initiated_by: Events.actor(:user, "operator"),
        causation_id: state.workspace_event_id,
        correlation_id: correlation_id
      )
    )
  end

  @impl true
  def handle_call({:send_message, _text}, _from, %{task: %Task{}} = state) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:send_message, _text}, _from, %{paused_reason: reason} = state)
      when not is_nil(reason) do
    {:reply, {:error, :turn_paused}, state}
  end

  def handle_call({:send_message, text}, _from, state) do
    turn = state.turn + 1
    correlation_id = Ecto.UUID.generate()

    {:ok, message} =
      Events.emit(
        state.session_id,
        "message.user",
        %{"text" => text, "turn" => turn},
        provenance_opts(:user, "operator", correlation_id: correlation_id)
      )

    loop_opts = state |> loop_opts(message.event_id, correlation_id) |> Keyword.put(:turn, turn)

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        state.runner.continue_turn(state.runner_state, text, loop_opts)
      end)

    state = cancel_idle_timer(state)
    {:reply, :ok, %{state | task: task, turn: turn, last_event_id: message.event_id}}
  end

  def handle_call({:extend_turn, _additional_rounds}, _from, %{task: %Task{}} = state) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:extend_turn, _additional_rounds}, _from, %{paused_reason: nil} = state) do
    {:reply, {:error, :not_paused}, state}
  end

  def handle_call({:extend_turn, additional_rounds}, _from, state) do
    if function_exported?(state.runner, :extend_turn, 3) do
      correlation_id = Ecto.UUID.generate()

      {:ok, extended} =
        Events.emit(
          state.session_id,
          "turn.extended",
          %{
            "turn" => state.turn,
            "additional_rounds" => additional_rounds,
            "reason" => to_string(state.paused_reason)
          },
          provenance_opts(:operator, "operator",
            initiated_by: Events.actor(:operator, "operator"),
            causation_id: state.last_event_id,
            correlation_id: correlation_id
          )
        )

      loop_opts = loop_opts(state, extended.event_id, correlation_id)

      task =
        Task.Supervisor.async_nolink(@task_supervisor, fn ->
          state.runner.extend_turn(state.runner_state, additional_rounds, loop_opts)
        end)

      {:reply, :ok, %{state | task: task, paused_reason: nil, last_event_id: extended.event_id}}
    else
      {:reply, {:error, :unsupported}, state}
    end
  end

  def handle_call(:close, _from, %{task: %Task{}} = state) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call(:close, _from, state) do
    Events.emit(
      state.session_id,
      "session.ended",
      %{
        "reason" => "closed",
        "stop_reason" => "closed"
      },
      provenance_opts(:operator, "operator", causation_id: state.last_event_id)
    )

    {:stop, :normal, :ok, cancel_idle_timer(state)}
  end

  def handle_call({:await_permission, request}, from, state) do
    {:ok, event} =
      Events.emit(
        state.session_id,
        "permission.check",
        pending_permission_payload(request),
        provenance_opts(:harness, "approval_gate",
          initiated_by: Events.actor(:agent, "model"),
          causation_id: request.causation_id,
          correlation_id: request.correlation_id
        )
      )

    timer =
      Process.send_after(self(), {:permission_timeout, event.event_id}, state.permission_timeout)

    pending = Map.put(state.pending, event.event_id, %{from: from, timer: timer})

    {:noreply, %{state | pending: pending}}
  end

  def handle_call({:decide, event_id, decision}, _from, state) do
    case Map.pop(state.pending, event_id) do
      {nil, _pending} ->
        {:reply, {:error, :not_pending}, state}

      {%{from: from, timer: timer}, pending} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, {decision, event_id, :operator})
        {:reply, :ok, %{state | pending: pending}}
    end
  end

  def handle_call(:cancel, _from, state) do
    Enum.each(state.pending, fn {_id, %{timer: timer}} -> Process.cancel_timer(timer) end)
    state = state |> cancel_idle_timer() |> resolve_idle_waiters({:error, :cancelled})

    # Graceful phase, step 1: signal every registered OS-level handle (bash
    # process trees now, runner Ports in Phase 4) — while the turn task still
    # lives, so each handle snapshots its tree with a live root (see
    # Stateagent.Cancel on the ordering).
    tokens = Cancel.stop_session(state.session_id)

    # Bounded drain, then the brutal-kill fallback: the signaled tree death
    # wakes the turn task, which may be mid-spine-write (emitting the tool
    # result it just observed). Let it reach a safe point before the kill:
    # DBConnection discards a pooled connection whose client is killed
    # mid-call, and losing the shared sandbox connection would crash the
    # terminal emission below with an ownership error. The kill also takes
    # the whole linked tool chain under the task.
    case state.task do
      nil ->
        :ok

      task ->
        _ = Task.yield(task, @cancel_task_drain_ms)
        _ = Task.shutdown(task, :brutal_kill)
        :ok
    end

    # Graceful phase, step 2: bounded grace for the signaled trees to die,
    # then SIGKILL the survivors. A hung hook costs at most the grace window.
    Cancel.reap(tokens, state.cancel_grace)

    emit_cancelled(state)

    {:stop, :normal, :ok, %{state | task: nil, pending: %{}}}
  end

  # Turn task finished.
  @impl true
  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | task: nil, last_event_id: latest_event_id(state.session_id)}

    case result do
      {:ok, turn_result} ->
        # Keep the full history and go idle, awaiting the next message.
        state =
          state
          |> Map.put(:runner_state, turn_result.runner_state)
          |> Map.put(:paused_reason, nil)
          |> arm_idle_timer()
          |> resolve_idle_waiters(:ok)

        {:noreply, state}

      {:error, reason, runner_state} ->
        # The runner owns the safe continuation state. Native round-budget
        # exhaustion retains the exact paused turn; other recoverable runner
        # failures keep their provider-defined fallback behavior.
        if state.runner.recoverable?(reason) do
          paused_reason =
            if reason == :max_turns_exceeded and
                 function_exported?(state.runner, :extend_turn, 3),
               do: reason

          state =
            state
            |> Map.put(:runner_state, runner_state)
            |> Map.put(:paused_reason, paused_reason)
            |> arm_idle_timer()
            |> resolve_idle_waiters(:ok)

          {:noreply, state}
        else
          state = resolve_idle_waiters(state, {:error, {:turn_failed, reason}})
          {:stop, :normal, state}
        end

      {:error, reason} ->
        if state.runner.recoverable?(reason) do
          # First turn: there is no continuation state to fall back to.
          Events.emit(
            state.session_id,
            "session.ended",
            %{"reason" => "error", "stop_reason" => to_string(reason)},
            provenance_opts(:harness, "session", causation_id: state.last_event_id)
          )

          state = resolve_idle_waiters(state, {:error, {:turn_failed, reason}})
          {:stop, :normal, state}
        else
          # The runner's trailing error event is the terminal marker.
          state = resolve_idle_waiters(state, {:error, {:turn_failed, reason}})
          {:stop, :normal, state}
        end
    end
  end

  # Turn task crashed without returning: emit the trailing error event.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    emit_loop_crash(state, reason)

    # The crash took the task's Cancel registrations with it, so the graceful
    # hooks may find nothing — but the OS work (bash trees, runner ports) is
    # very much still alive. Drain whatever is still registered, then reap the
    # remaining recorded trees via the durable spawn ledger.
    tokens = Cancel.stop_session(state.session_id)
    Cancel.reap(tokens, state.cancel_grace)

    ProcessLedger.reap_session(state.session_id, state.cancel_grace,
      reason: :task_crash,
      causation_id: state.last_event_id
    )

    state =
      state
      |> Map.put(:task, nil)
      |> resolve_idle_waiters({:error, {:turn_crashed, reason}})

    {:stop, :normal, state}
  end

  def handle_info({:await_idle, caller, request_ref, timeout}, state) do
    cond do
      state.task == nil ->
        send(caller, {:session_idle, request_ref, :ok})
        {:noreply, state}

      map_size(state.idle_waiters) >= @max_idle_waiters ->
        send(caller, {:session_idle, request_ref, {:error, :too_many_waiters}})
        {:noreply, state}

      true ->
        monitor = Process.monitor(caller)

        timer =
          if timeout == :infinity,
            do: nil,
            else: Process.send_after(self(), {:idle_wait_timeout, request_ref}, timeout)

        waiter = %{caller: caller, monitor: monitor, timer: timer}

        {:noreply,
         %{
           state
           | idle_waiters: Map.put(state.idle_waiters, request_ref, waiter),
             idle_waiter_monitors: Map.put(state.idle_waiter_monitors, monitor, request_ref)
         }}
    end
  end

  def handle_info({:idle_wait_timeout, request_ref}, state) do
    case pop_idle_waiter(state, request_ref, cancel_timer?: false) do
      {nil, state} ->
        {:noreply, state}

      {%{caller: caller}, state} ->
        send(caller, {:session_idle, request_ref, {:error, :timeout}})
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.fetch(state.idle_waiter_monitors, monitor) do
      :error -> {:noreply, state}
      {:ok, request_ref} -> {:noreply, elem(pop_idle_waiter(state, request_ref), 1)}
    end
  end

  def handle_info({:permission_timeout, event_id}, state) do
    case Map.pop(state.pending, event_id) do
      {nil, _pending} ->
        {:noreply, state}

      {%{from: from}, pending} ->
        GenServer.reply(from, {:deny, event_id, :timeout})
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(:idle_timeout, %{task: nil} = state) do
    Events.emit(
      state.session_id,
      "session.ended",
      %{"reason" => "idle_timeout", "stop_reason" => "idle_timeout"},
      provenance_opts(:harness, "idle_timeout", causation_id: state.last_event_id)
    )

    {:stop, :normal, state}
  end

  # A stale idle-timeout that raced a new turn: ignore.
  def handle_info(:idle_timeout, state), do: {:noreply, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    _state = resolve_idle_waiters(state, {:error, {:session_terminated, reason}})

    # A supervisored shutdown with a live turn would otherwise leak the OS
    # work underneath it: run the same graceful-cancel sequence as an
    # explicit cancel (signal while the task still lives, kill, reap).
    tokens = Cancel.stop_session(state.session_id)

    case state.task do
      nil ->
        :ok

      task ->
        _ = Task.yield(task, @cancel_task_drain_ms)
        _ = Task.shutdown(task, :brutal_kill)
        :ok
    end

    Cancel.reap(tokens, state.cancel_grace)
    ProcessLedger.reap_session(state.session_id, state.cancel_grace, reason: :session_terminated)

    :ok
  end

  defp loop_opts(state, causation_id, correlation_id) do
    session = self()

    Keyword.merge(state.opts,
      session_id: state.session_id,
      workspace: state.workspace,
      selections: state.selection_policy,
      causation_id: causation_id,
      correlation_id: correlation_id,
      runner_id: state.selection_policy.runner_id,
      turn_deadline_ms: state.turn_deadline_ms,
      on_permission: fn request ->
        {decision, pending_id, source} =
          GenServer.call(session, {:await_permission, request}, :infinity)

        {:ok, event} = emit_permission_decision(request, decision, pending_id, source)
        {decision, event.event_id, decision_actor(source)}
      end
    )
  end

  defp latest_event_id(session_id), do: Events.latest_event_id(session_id)

  # The orchestration pattern, recorded in the payload's string form. Sessions
  # started outside Agent.start_session (tests, direct harness use) get the
  # built-in default, matching SessionStart's resolution tail.
  defp recorded_pattern(nil), do: SessionStart.default_orchestration_pattern() |> to_string()
  defp recorded_pattern(pattern) when is_atom(pattern), do: to_string(pattern)
  defp recorded_pattern(pattern) when is_binary(pattern), do: pattern

  defp pending_permission_payload(request) do
    %{
      "tool_use_id" => request.tool_use_id,
      "name" => request.name,
      "input" => request.input,
      "status" => "pending"
    }
  end

  defp emit_permission_decision(request, decision, pending_id, source) do
    status = if decision == :allow, do: "allowed", else: "denied"

    {actor_type, actor_id} =
      if source == :operator, do: {:operator, "operator"}, else: {:harness, "permission_timeout"}

    Events.emit(
      request.session_id,
      "permission.check",
      %{
        "tool_use_id" => request.tool_use_id,
        "name" => request.name,
        "input" => request.input,
        "status" => status
      },
      provenance_opts(actor_type, actor_id,
        causation_id: pending_id,
        correlation_id: request.correlation_id
      )
    )
  end

  defp decision_actor(:operator), do: Events.actor(:operator, "operator")
  defp decision_actor(:timeout), do: Events.actor(:harness, "permission_timeout")

  defp arm_idle_timer(state) do
    state = cancel_idle_timer(state)
    %{state | idle_timer: Process.send_after(self(), :idle_timeout, state.idle_timeout)}
  end

  defp cancel_idle_timer(%{idle_timer: nil} = state), do: state

  defp cancel_idle_timer(%{idle_timer: timer} = state) do
    Process.cancel_timer(timer)

    receive do
      :idle_timeout -> :ok
    after
      0 -> :ok
    end

    %{state | idle_timer: nil}
  end

  defp resolve_idle_waiters(state, result) do
    Enum.reduce(Map.keys(state.idle_waiters), state, fn request_ref, state ->
      case pop_idle_waiter(state, request_ref) do
        {nil, state} ->
          state

        {%{caller: caller}, state} ->
          send(caller, {:session_idle, request_ref, result})
          state
      end
    end)
  end

  defp pop_idle_waiter(state, request_ref, opts \\ []) do
    case Map.pop(state.idle_waiters, request_ref) do
      {nil, _waiters} ->
        {nil, state}

      {%{monitor: monitor, timer: timer} = waiter, waiters} ->
        Process.demonitor(monitor, [:flush])

        if timer && Keyword.get(opts, :cancel_timer?, true) do
          Process.cancel_timer(timer, async: false, info: false)

          receive do
            {:idle_wait_timeout, ^request_ref} -> :ok
          after
            0 -> :ok
          end
        end

        {waiter,
         %{
           state
           | idle_waiters: waiters,
             idle_waiter_monitors: Map.delete(state.idle_waiter_monitors, monitor)
         }}
    end
  end

  defp emit_cancelled(state) do
    Events.emit(
      state.session_id,
      "session.ended",
      %{"reason" => "cancelled", "stop_reason" => "cancelled"},
      provenance_opts(:operator, "operator", causation_id: state.last_event_id)
    )
  end

  defp emit_loop_crash(state, reason) do
    Events.emit(
      state.session_id,
      "error",
      %{"stage" => "session", "reason" => "loop_crashed", "detail" => inspect(reason)},
      provenance_opts(:harness, "task_supervisor", causation_id: state.last_event_id)
    )
  end

  defp provenance_opts(type, id, opts) do
    {event_opts, provenance_opts} = Keyword.split(opts, [:causation_id, :correlation_id])
    Keyword.put(event_opts, :provenance, Events.provenance(type, id, provenance_opts))
  end

  defp runner_state_size(state) when is_list(state), do: length(state)

  defp runner_state_size(%Stateagent.Runner.Native.ContextState{} = state),
    do: Stateagent.Runner.Native.ContextState.message_count(state)

  defp runner_state_size(_state), do: nil
end
