defmodule Stateagent.Agent do
  @moduledoc """
  Public entry point for running conversational agents as supervised
  processes.

  `start_session/2` starts one `Stateagent.Agent.Session` GenServer under
  `Stateagent.SessionSupervisor` (a `DynamicSupervisor` with `:temporary`
  children) and returns the session id. The session is registered in
  `Stateagent.AgentRegistry` under that id, so everything else — messages,
  decisions, cancellation, liveness checks — addresses it by session id,
  never by pid.

  Sessions are multi-turn: after the first turn completes the process goes
  idle, `send_message/2` starts the next turn over the accumulated
  history, and the session ends only on `close/1`, `cancel/1`, the idle
  timeout, or an unrecoverable error (see the decision matrix in
  `Stateagent.Agent.Session`). A dead session can be resurrected under
  the same id with `resume_session/2`.

  All commands to a running session go through this module (or
  `Stateagent.Agent.Session` directly); `Stateagent.Events.Sessions` stays
  read-only by contract.
  """

  alias Stateagent.Agent.ContextStrategy
  alias Stateagent.Agent.Session
  alias Stateagent.Agent.SessionStart
  alias Stateagent.Delegation.CapabilitySnapshot
  alias Stateagent.Events
  alias Stateagent.Events.Sessions
  alias Stateagent.Projects
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Selections
  alias Stateagent.Workspaces
  alias Stateagent.Workspaces.Workspace

  @doc """
  Starts a supervised agent session for `prompt` (its first turn runs
  immediately).

  Options are those of the configured `Stateagent.Runner.first_turn/2` (`:model`,
  `:max_tokens`, `:max_turns`, `:stream`, `:system` — passed through
  untouched; the session is prompt-agnostic and system-prompt resolution
  happens in the loop, see `Stateagent.Agent.SystemPrompt`) plus:

    * `:session_id` — reuse a specific session id (default: generated)
    * `:permission_timeout` — ms to wait for an operator decision on an
      approval-requiring tool before denying it (default: configured
      `:stateagent, :permission_timeout_ms`, falling back to 5 minutes)
    * `:idle_timeout` — ms an idle session waits for the next
      `send_message/2` before ending itself with `"reason" =>
      "idle_timeout"` (default: configured
      `:stateagent, :session_idle_timeout_ms`, falling back to 30 minutes)
    * `:cancel_grace_ms` — ms a `cancel/1` gives graceful-cancel hooks
      (e.g. the bash tool's SIGTERM'd process tree) to die before
      escalating to SIGKILL (default: configured
      `:stateagent, :cancel_grace_ms`, falling back to 2 seconds — see
      "Cancel sequence" in `Stateagent.Agent.Session`)
    * `:runner` — module implementing `Stateagent.Runner` (default:
      `Stateagent.Runner.Catalog.default/0`, the configured catalog default)
    * `:model_id` — runner-scoped public model id requested for this session
    * `:permission_mode_id` — runner-scoped public permission-mode id requested
      for this session (default: the persona's permission mode, if it has one)
    * `:expected_selections` — optional public selection snapshot from a
      pre-launch preview; fresh runner resolution must match it exactly or the
      launch fails closed
    * `:permission_acknowledgement` — the exact public acknowledgement context
      returned by `Stateagent.Runner.SelectionPolicy.permission_acknowledgement/2`;
      required when the freshly resolved permission mode materially broadens
      access
    * `:context_strategy` — `:full_conversation` (default) or native-only
      `:summary_working_memory`
    * `:context_recent_turns` — positive count of recent complete turns retained
      verbatim by summary working memory (default: 2); persisted for restoration
    * `:orchestration_pattern` — explicit session choice of
      `:autonomous_delegator` | `:prompt_feeder` | `:serial_pipeline`;
      falls back to the project default, then
      `:autonomous_delegator`. Recorded in the `session.started` payload and
      carried into the loop config
    * `:pipeline_stage_count` — positive declared stage count for a serial
      pipeline. When `delegation_limits` has no operator-set `max_budget`, the
      stage count becomes its default; an explicit limit remains authoritative
    * `:persona_id` — explicit session choice of a durable persona; its FULL
      TEXT is snapshotted into the `session.started` payload (never
      only its id, so a replay does not depend on the persona still
      existing). Falls back to the project default persona, then none. A
      persona id that no longer resolves fails closed, and so does a persona
      with a tool allowlist on a runner that cannot enforce it
      (`{:error, {:tool_allowlist_unsupported, runner_id}}`)
    * `:persona_snapshot` — pre-resolved full-text persona snapshot for
      callers that already hold one (validated with
      `SessionStart.restore_persona/1`); outranks `:persona_id`
    * `:project` — a `Stateagent.Projects.Project` or project id whose
      canonical folder becomes the session workspace (default: `nil`, which
      creates an isolated repository-local temporary workspace)

  A successful return means the prompt-bearing `session.started` event is
  already durable and queryable; first-turn runner work continues
  asynchronously. Returns `{:ok, session_id}`, or `{:error,
  :already_started}` when a session with that id is already running.
  """
  @spec start_session(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def start_session(prompt, opts \\ []) when is_binary(prompt) do
    {session_id, opts} = Keyword.pop_lazy(opts, :session_id, &generate_session_id/0)
    {project, opts} = Keyword.pop(opts, :project)
    {project_id, opts} = Keyword.pop(opts, :project_id)
    project = project || project_id

    if alive?(session_id) do
      {:error, :already_started}
    else
      case Workspaces.preview_new(session_id, project) do
        {:ok, %Workspace{} = target} ->
          with {:ok, session_start, opts} <- resolve_session_start(opts, target),
               runner = Keyword.get(opts, :runner, Catalog.default()),
               :ok <-
                 SessionStart.check_tool_allowlist(session_start.persona, Catalog.id(runner)),
               opts = default_permission_mode(opts, session_start.persona),
               {:ok, opts} <- resolve_new_delegation_capabilities(opts),
               {:ok, selection_policy, opts} <- resolve_new_selections(session_id, opts, target),
               {:ok, %Workspace{} = workspace} <-
                 Workspaces.resolve_prepared_new(session_id, target),
               {:ok, context_recent_turns} <-
                 ContextStrategy.normalize_recent_turn_limit(
                   Keyword.get(opts, :context_recent_turns)
                 ),
               {:ok, context_strategy} <-
                 ContextStrategy.select(
                   session_id,
                   selection_policy.runner_id,
                   Keyword.get(opts, :context_strategy),
                   causation_id: latest_event_id(session_id)
                 ) do
            opts =
              opts
              |> Keyword.put(:context_strategy, context_strategy)
              |> Keyword.put(:context_recent_turns, context_recent_turns)
              |> Keyword.put(:orchestration_pattern, session_start.orchestration_pattern)
              |> Keyword.put(:persona_snapshot, session_start.persona)

            start_child(session_id, {:prompt, prompt}, workspace, selection_policy, opts)
          end

        {:error, _reason} ->
          # Preserve the workspace resolver's durable failure event for an
          # invalid target. Pure preview itself never emits.
          Workspaces.resolve_new(session_id, project)
      end
    end
  end

  @doc """
  Resurrects a DEAD session under its original id.

  The message history is rebuilt from the event log — the last
  `llm.request`'s verbatim messages plus the last completed response's
  assistant message (see `Stateagent.Events.Sessions.rebuild_messages/1`).
  The session starts idle (no turn runs) and emits `session.started` with
  `"resumed" => true` as the rebirth marker; continue it with
  `send_message/2`. Turn numbering continues from where the log left off.

  The durable runner, effective model/permission public ids, and schema-v2
  semantic fingerprint are restored from the original `session.started` and
  revalidated against current runner capabilities; changed defaults and caller
  selection/context-retention overrides are ignored. Older schema-v1 selection
  snapshots retain id/source-only compatibility.
  A caller-supplied `:runner` is used only to make a non-catalog test or future
  runner module available, and its advertised runner id must match the stored
  id. Other options are those of `start_session/2` minus
  `:session_id`/`:system` (the rebuilt history already contains the original
  system message).

  Returns `{:ok, session_id}`, `{:error, :already_started}` if the session
  is still alive, `{:error, :not_found}` if the log has no events for the
  id, or `{:error, :not_resumable}` if no history can be rebuilt (e.g. the
  session died before its first `llm.request`, or its runner keeps the
  conversation outside the event log).
  """
  @spec resume_session(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resume_session(session_id, opts \\ []) do
    opts =
      Keyword.drop(opts, [
        :project,
        :project_id,
        :model_id,
        :permission_mode_id,
        :context_strategy,
        :context_recent_turns,
        :orchestration_pattern,
        :persona_id,
        :persona_snapshot
      ])

    events = Events.list_session(session_id)

    cond do
      alive?(session_id) ->
        {:error, :already_started}

      events == [] ->
        {:error, :not_found}

      not runner_resumable?(events) ->
        {:error, :not_resumable}

      true ->
        case Sessions.rebuild_messages(events) do
          [] ->
            {:error, :not_resumable}

          messages ->
            turns_so_far = Enum.count(events, &(&1.type == "turn.started"))

            case Workspaces.preview_restoration(session_id, events) do
              {:ok, %Workspace{} = target} ->
                with {:ok, opts} <- restore_session_start(events, opts),
                     :ok <- check_restored_tool_allowlist(events, opts),
                     {:ok, opts} <- restore_delegation_capabilities(events, opts),
                     {:ok, selection_policy, opts} <-
                       resolve_restored_selections(session_id, events, opts, target),
                     {:ok, %Workspace{} = workspace} <-
                       Workspaces.resolve_prepared_restoration(session_id, target),
                     context_strategy = ContextStrategy.load(events),
                     {:ok, context_strategy} <-
                       ContextStrategy.select(
                         session_id,
                         selection_policy.runner_id,
                         context_strategy,
                         restored: true,
                         causation_id: latest_event_id(session_id)
                       ) do
                  opts =
                    opts
                    |> Keyword.put(:context_strategy, context_strategy)
                    |> Keyword.put(
                      :context_recent_turns,
                      ContextStrategy.load_recent_turn_limit(events)
                    )

                  runner_state =
                    restore_runner_state(selection_policy.runner, messages, events, opts)

                  start_child(
                    session_id,
                    {:resume, runner_state, turns_so_far},
                    workspace,
                    selection_policy,
                    opts
                  )
                end

              {:error, _reason} ->
                Workspaces.resolve_restoration(session_id, events)
            end
        end
    end
  end

  defp start_child(session_id, start, workspace, selection_policy, opts) do
    workspace_event_id =
      session_id
      |> Events.list_session()
      |> Enum.reverse()
      |> Enum.find_value(fn
        %{type: "workspace.resolved", event_id: event_id} -> event_id
        _event -> nil
      end)

    case DynamicSupervisor.start_child(
           Stateagent.SessionSupervisor,
           {Session, {session_id, start, workspace, workspace_event_id, selection_policy, opts}}
         ) do
      {:ok, _pid} -> {:ok, session_id}
      {:error, {:already_started, _pid}} -> {:error, :already_started}
      {:error, reason} -> {:error, reason}
    end
  end

  # A runner that keeps the conversation behind a handle the log cannot
  # restore says so with `resumable?/0`. Rebuilt messages are no substitute:
  # the runner would crash on them at the next turn.
  defp runner_resumable?(events) do
    with {:ok, %{runner_id: runner_id}} <- SelectionPolicy.load_session(events),
         {:ok, runner} <- Catalog.fetch(runner_id),
         true <- Code.ensure_loaded?(runner) and function_exported?(runner, :resumable?, 0) do
      runner.resumable?()
    else
      _no_objection -> true
    end
  end

  defp check_restored_tool_allowlist(events, opts) do
    runner_id =
      case SelectionPolicy.load_session(events) do
        {:ok, %{runner_id: runner_id}} -> runner_id
        _legacy -> opts |> Keyword.get(:runner, Catalog.default()) |> Catalog.id()
      end

    SessionStart.check_tool_allowlist(opts[:persona_snapshot], runner_id)
  end

  # The persona's mode stands in for a missing session choice, so it goes
  # through the same validation and acknowledgement as one.
  defp default_permission_mode(opts, persona) do
    case opts[:permission_mode_id] || SessionStart.permission_mode_id(persona) do
      nil -> opts
      mode_id -> Keyword.put(opts, :permission_mode_id, mode_id)
    end
  end

  defp restore_runner_state(runner, messages, events, opts) do
    if function_exported?(runner, :restore_state, 3),
      do: runner.restore_state(messages, events, opts),
      else: messages
  end

  defp latest_event_id(session_id), do: Events.latest_event_id(session_id)

  # Session-start persona + pattern resolution: project
  # default → explicit session choice, snapshotted full-text for the
  # session.started payload and the loop config.
  defp resolve_session_start(opts, %Workspace{} = workspace) do
    project = workspace.project_id && Projects.get_project(workspace.project_id)

    with {:ok, resolution} <- SessionStart.resolve(opts, project) do
      {:ok, resolution, opts}
    end
  end

  # Resume restores the ORIGINAL session-start resolution, not a re-resolve:
  # the snapshot is the replay-stable record (persona rows are mutable and
  # deletable; the log is not). Pre-persona logs have neither key and restore
  # to the built-in defaults; present-but-invalid snapshots fail closed.
  defp restore_session_start(events, opts) do
    original =
      Enum.find(events, &(&1.type == "session.started" and &1.payload["resumed"] != true))

    payload = (original && original.payload) || %{}

    with {:ok, persona} <- restore_recorded_persona(Map.fetch(payload, "persona")),
         {:ok, pattern} <- restore_recorded_pattern(Map.fetch(payload, "orchestration_pattern")) do
      {:ok, Keyword.merge(opts, orchestration_pattern: pattern, persona_snapshot: persona)}
    end
  end

  defp restore_recorded_persona(:error), do: {:ok, nil}
  defp restore_recorded_persona({:ok, nil}), do: {:ok, nil}
  defp restore_recorded_persona({:ok, snapshot}), do: SessionStart.restore_persona(snapshot)

  defp restore_recorded_pattern(:error), do: {:ok, SessionStart.default_orchestration_pattern()}

  defp restore_recorded_pattern({:ok, pattern}),
    do: SessionStart.validate_orchestration_pattern(pattern)

  defp resolve_new_delegation_capabilities(opts) do
    case Keyword.get(opts, :delegation_capability_evidence) do
      evidence when is_map(evidence) ->
        with {:ok, snapshot} <- CapabilitySnapshot.restore(evidence),
             true <-
               Keyword.get(opts, :delegation_profiles, snapshot.profiles) == snapshot.profiles,
             true <- Keyword.get(opts, :delegation_models, snapshot.models) == snapshot.models do
          {:ok, put_delegation_snapshot(opts, snapshot)}
        else
          false -> {:error, :delegation_capability_snapshot_mismatch}
          error -> error
        end

      nil ->
        resolve_unrecorded_delegation_capabilities(opts)
    end
  end

  defp resolve_unrecorded_delegation_capabilities(opts) do
    case {Keyword.get(opts, :delegation_profiles), Keyword.get(opts, :delegation_models)} do
      {nil, nil} ->
        runner = Keyword.get(opts, :runner, Catalog.default())

        if delegation_capable?(runner) do
          case runner.delegation_capabilities(opts) do
            {:ok, snapshot} -> {:ok, put_delegation_snapshot(opts, snapshot)}
            {:error, _reason} = error -> error
          end
        else
          with {:ok, snapshot} <- CapabilitySnapshot.from_public([], %{}) do
            {:ok, put_delegation_snapshot(opts, snapshot)}
          end
        end

      {profiles, models} when is_list(profiles) and is_map(models) ->
        with {:ok, snapshot} <- CapabilitySnapshot.from_public(profiles, models) do
          {:ok, put_delegation_snapshot(opts, snapshot)}
        end

      _ ->
        {:error, :invalid_delegation_capabilities}
    end
  end

  defp delegation_capable?(runner) when is_atom(runner) do
    Code.ensure_loaded?(runner) and function_exported?(runner, :delegation_capabilities, 1)
  end

  defp delegation_capable?(_runner), do: false

  defp restore_delegation_capabilities(events, opts) do
    evidence =
      events
      |> Enum.find(&(&1.type == "session.started" and &1.payload["resumed"] != true))
      |> case do
        nil -> nil
        event -> event.payload["delegation_capabilities"]
      end

    case evidence do
      nil ->
        resolve_unrecorded_delegation_capabilities(opts)

      evidence ->
        with {:ok, snapshot} <- CapabilitySnapshot.restore(evidence) do
          {:ok, put_delegation_snapshot(opts, snapshot)}
        end
    end
  end

  defp put_delegation_snapshot(opts, snapshot) do
    opts
    |> Keyword.put(:delegation_profiles, snapshot.profiles)
    |> Keyword.put(:delegation_models, snapshot.models)
    |> Keyword.put(:delegation_capability_evidence, snapshot.evidence)
    |> Keyword.delete(:delegation_capability_opts)
  end

  defp resolve_new_selections(session_id, opts, workspace, verify_acknowledgement? \\ true) do
    {runner, opts} = Keyword.pop(opts, :runner, Catalog.default())
    {model_id, opts} = Keyword.pop(opts, :model_id)
    {permission_mode_id, opts} = Keyword.pop(opts, :permission_mode_id)
    {expected_selections, opts} = Keyword.pop(opts, :expected_selections)
    {permission_acknowledgement, opts} = Keyword.pop(opts, :permission_acknowledgement)
    {selection_opts, opts} = selection_opts_and_session_opts(opts, workspace)

    with {:ok, requested} <-
           RequestedSelections.new(
             model_id: model_id,
             permission_mode_id: permission_mode_id
           ) do
      context = Selections.start(session_id, requested, runner, :fresh)

      selection_opts =
        Keyword.put(selection_opts, :selection_observer, Selections.observer(context))

      case Selections.preview(runner, requested, selection_opts) do
        {:ok, selection_policy} ->
          result =
            with :ok <- SelectionPolicy.verify_expected(selection_policy, expected_selections),
                 acknowledgement_result <-
                   verify_permission_acknowledgement(
                     selection_policy,
                     workspace,
                     permission_acknowledgement,
                     verify_acknowledgement?
                   ),
                 {:ok, _confirmation} <-
                   Selections.confirmation(
                     context,
                     selection_policy,
                     permission_acknowledgement,
                     acknowledgement_result
                   ),
                 :ok <- acknowledgement_result,
                 {:ok, _resolved} <- Selections.resolved(context, selection_policy) do
              {:ok, selection_policy, opts}
            end

          case result do
            {:ok, _, _} = ok ->
              ok

            {:error, reason} = error ->
              Selections.rejected(context, reason, rejection_phase(reason))
              error
          end

        {:error, reason} = error ->
          Selections.rejected(context, reason)
          error
      end
    end
  end

  defp resolve_restored_selections(session_id, events, opts, workspace) do
    case SelectionPolicy.load_session(events) do
      :legacy ->
        # Pre-selection session logs retain their historical compatibility:
        # current defaults are resolved without inventing an acknowledgement
        # that could not have been persisted at the time.
        resolve_new_selections(session_id, opts, workspace, false)

      {:ok, stored} ->
        with {:ok, runner, opts} <- restored_runner(stored.runner_id, opts),
             {selection_opts, opts} <- selection_opts_and_session_opts(opts, workspace) do
          context = Selections.start(session_id, stored.requested, runner, :restoration)

          selection_opts =
            Keyword.put(selection_opts, :selection_observer, Selections.observer(context))

          case SelectionPolicy.restore(runner, stored, selection_opts) do
            {:ok, selection_policy} ->
              case Selections.resolved(context, selection_policy) do
                {:ok, _resolved} ->
                  {:ok, selection_policy, opts}

                {:error, reason} = error ->
                  Selections.rejected(context, reason, :restoration)
                  error
              end

            {:error, reason} = error ->
              Selections.rejected(context, reason, :restoration)
              error
          end
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp workspace_selection_opts(opts, %Workspace{} = workspace) do
    opts
    |> Keyword.put(:directory, workspace.path)
    |> Keyword.put(:workspace, workspace)
  end

  defp selection_opts_and_session_opts(opts, workspace) do
    {capability_loader, session_opts} = Keyword.pop(opts, :capability_loader)
    session_opts = Keyword.delete(session_opts, :capabilities)
    selection_opts = workspace_selection_opts(session_opts, workspace)

    selection_opts =
      if capability_loader,
        do: Keyword.put(selection_opts, :capability_loader, capability_loader),
        else: selection_opts

    {selection_opts, session_opts}
  end

  defp verify_permission_acknowledgement(_policy, _workspace, _given, false), do: :ok

  defp verify_permission_acknowledgement(policy, workspace, given, true),
    do: SelectionPolicy.verify_permission_acknowledgement(policy, workspace, given)

  defp rejection_phase({:selection_preview_changed, _expected, _actual}), do: :preview
  defp rejection_phase({:permission_acknowledgement_required, _expected}), do: :confirmation
  defp rejection_phase({:permission_acknowledgement_invalid, _expected}), do: :confirmation
  defp rejection_phase(_reason), do: :validation

  defp restored_runner(runner_id, opts) do
    case Catalog.fetch(runner_id) do
      {:ok, runner} ->
        {_ignored, opts} = Keyword.pop(opts, :runner)
        {:ok, runner, opts}

      :error ->
        case Keyword.pop(opts, :runner) do
          {nil, _opts} -> {:error, {:runner_unavailable, runner_id}}
          {runner, opts} -> {:ok, runner, opts}
        end
    end
  end

  @doc "Sends the next user message to an idle session. See `Stateagent.Agent.Session.send_message/2`."
  defdelegate send_message(session_id, text), to: Session

  @doc "Extends a round-budget-paused turn by 10 or 25 rounds without losing progress."
  defdelegate extend_turn(session_id, additional_rounds), to: Session

  @doc "Closes an idle session (`session.ended`, reason `\"closed\"`). See `Stateagent.Agent.Session.close/1`."
  defdelegate close(session_id), to: Session

  @doc "Resolves a pending permission check. See `Stateagent.Agent.Session.decide/3`."
  defdelegate decide(session_id, event_id, decision), to: Session

  @doc "Cancels a session, mid-turn or idle. See `Stateagent.Agent.Session.cancel/1`."
  defdelegate cancel(session_id), to: Session

  @doc "Waits for Session-owned semantic quiescence. See `Stateagent.Agent.Session.await_idle/2`."
  @spec await_idle(String.t(), non_neg_integer() | :infinity) ::
          :ok
          | {:error,
             :not_found
             | :timeout
             | :cancelled
             | :too_many_waiters
             | {:turn_failed, term()}
             | {:turn_crashed, term()}
             | {:session_terminated, term()}}
  def await_idle(session_id, timeout) do
    case Session.whereis(session_id) do
      nil -> {:error, :not_found}
      pid -> Session.await_idle(pid, timeout)
    end
  end

  @doc "The pid of a running session, or `nil`."
  defdelegate whereis(session_id), to: Session

  @doc "Whether a session process is currently alive."
  defdelegate alive?(session_id), to: Session

  @doc "Generates a fresh session id (`\"sess-\" <> 16 hex chars`)."
  @spec generate_session_id() :: String.t()
  def generate_session_id do
    "sess-" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
  end
end
