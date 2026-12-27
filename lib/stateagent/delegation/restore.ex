defmodule Stateagent.Delegation.Restore do
  @moduledoc """
  Pure reconciliation folds for delegated children.

  The event log is authoritative: on demand and after a process restart this
  module rebuilds the live child map from durable delegation events, replaying
  any terminal outcome that landed while a child was unattached. It owns no
  process or subscription state, so `Stateagent.Delegation.Lifecycle` stays a
  thin supervisor over the result.
  """

  alias Stateagent.Agent.Session
  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Events
  alias Stateagent.Workspaces
  alias Stateagent.Workspaces.Workspace

  @doc "Rebuilds delegated children for `parent` from the durable event log."
  @spec children(String.t(), map()) :: {map(), [map()]}
  def children(parent, children) do
    folded = DelegationEvents.fold(Events.list_session(parent))

    Enum.reduce(folded.delegations, {children, []}, fn {id, node}, {acc, restored} ->
      key = {parent, id}
      sid = node.child["session_id"]

      cond do
        not is_binary(sid) ->
          {acc, restored}

        node.status in [:completed, :failed, :cancelled] ->
          child = terminal_child(parent, id, node, sid)
          {Map.put(acc, key, child), [child | restored]}

        node.status == :running ->
          case Map.get(acc, key) do
            %{session_id: ^sid, status: :running} = child ->
              {acc, [child | restored]}

            _missing_or_stale ->
              child = restore_running_child(parent, id, node, sid)
              {Map.put(acc, key, child), [child | restored]}
          end

        true ->
          {acc, restored}
      end
    end)
  end

  @doc "Builds a terminal child from an already-terminal delegation node."
  @spec terminal_child(String.t(), String.t(), map(), String.t()) :: map()
  def terminal_child(parent, id, node, sid) do
    Events.unsubscribe_session(sid)

    %{
      session_id: sid,
      context: context(parent, id, node),
      status: node.status,
      selection: restored_selection(node),
      monitor_ref: nil
    }
  end

  @doc """
  Folds the latest settled outcome from a child's event log, or `nil` while its
  current turn is undecided.

  An `error` event alone does not settle a child. Runners record `tool.call`
  errors and hand them back to the model, and can follow an error with
  `turn.completed`. An error they cannot recover from stops the session without
  any later event, so a trailing error counts as the failure only once the
  session is `:stopped`. Live observation (after `:DOWN`) and restoration both
  decide through this function.
  """
  @spec latest_child_outcome([Stateagent.Events.Event.t()], :alive | :stopped) ::
          {:completed | :failed | :cancelled, Stateagent.Events.Event.t()} | nil
  def latest_child_outcome(events, liveness) do
    case Enum.reduce(events, nil, &fold_outcome/2) do
      {:failed, %{type: "error"}} when liveness == :alive -> nil
      outcome -> outcome
    end
  end

  # A new message or turn reopens the child's work.
  defp fold_outcome(%{type: type}, _outcome)
       when type in ["message.user", "turn.started", "turn.extended"],
       do: nil

  defp fold_outcome(%{type: "turn.completed"} = event, _outcome), do: {:completed, event}
  defp fold_outcome(%{type: "error", payload: %{"stage" => "tool.call"}}, outcome), do: outcome
  defp fold_outcome(%{type: "error"} = event, _outcome), do: {:failed, event}

  # Closing, cancelling or timing out an idle session does not undo the turn it
  # had already completed.
  defp fold_outcome(%{type: "session.ended"}, {:completed, _event} = outcome), do: outcome

  defp fold_outcome(%{type: "session.ended", payload: %{"reason" => "cancelled"}} = event, _),
    do: {:cancelled, event}

  defp fold_outcome(%{type: "session.ended"} = event, _outcome), do: {:failed, event}
  defp fold_outcome(_event, outcome), do: outcome

  @doc "Shapes a replayed terminal outcome for the launch path."
  @spec terminal_event(map(), String.t(), atom(), Stateagent.Events.Event.t()) ::
          {:ok, map()}
  def terminal_event(context, child_id, :completed, event),
    do:
      DelegationEvents.completed(context, %{
        child: %{session_id: child_id},
        child_event_id: event.event_id,
        result: bounded(event.payload)
      })

  def terminal_event(context, child_id, :cancelled, event),
    do:
      DelegationEvents.cancelled(context, %{
        child: %{session_id: child_id},
        child_event_id: event.event_id,
        reason: "child_session_cancelled"
      })

  def terminal_event(context, child_id, :failed, event),
    do:
      DelegationEvents.failed(context, %{
        child: %{session_id: child_id},
        child_event_id: event.event_id,
        partial_result: bounded(event.payload),
        retry: "explicit_new_delegation_required"
      })

  @doc "Reconciles a monitored child whose process went down."
  @spec reconcile_stopped_child(map(), term()) :: map()
  def reconcile_stopped_child(child, reason) do
    node =
      child.context.session_id
      |> Events.list_session()
      |> DelegationEvents.fold()
      |> get_in([:delegations, child.context.delegation_id])

    cond do
      is_nil(node) ->
        fail_child_context(child, {:child_process_down, reason, :delegation_event_missing})

      node.status in [:completed, :failed, :cancelled] ->
        terminal_child(
          child.context.session_id,
          child.context.delegation_id,
          node,
          child.session_id
        )

      true ->
        case latest_child_outcome(Events.list_session(child.session_id), :stopped) do
          nil ->
            fail_restoration(
              child.context.session_id,
              child.context.delegation_id,
              node,
              child.session_id,
              {:child_process_down, reason}
            )

          outcome ->
            finish_restored_child(
              child.context.session_id,
              child.context.delegation_id,
              node,
              child.session_id,
              outcome,
              Map.get(child, :cancel_opts, [])
            )
        end
    end
  end

  @doc "Bounded, redaction-safe view of a child event payload."
  @spec bounded(term()) :: map()
  def bounded(value) when is_map(value),
    do:
      value
      |> Map.take(["final_text", "stop_reason", "turn", "reason", "stage"])
      |> Map.update("final_text", nil, &String.slice(to_string(&1), 0, 8_000))

  def bounded(value), do: %{"detail" => inspect(value, limit: 50, printable_limit: 8_000)}

  @doc "Delegation event context derived from a folded node."
  @spec context(String.t(), String.t(), map()) :: map()
  def context(parent, id, node),
    do: %{
      session_id: parent,
      delegation_id: id,
      causation_id: node.last_event_id,
      correlation_id: node.correlation_id
    }

  defp restore_running_child(parent, id, node, sid) do
    Events.subscribe_session(sid)

    # A live child is reattached even when its workspace no longer validates:
    # recording it as failed would leave it running with nothing to stop it.
    case Session.whereis(sid) do
      pid when is_pid(pid) ->
        monitor_ref = Process.monitor(pid)

        # Subscription precedes the durable fold, so a terminal event cannot
        # fall into the gap between replay and live observation.
        case latest_child_outcome(Events.list_session(sid), :alive) do
          nil ->
            %{
              session_id: sid,
              context: context(parent, id, node),
              status: :running,
              selection: restored_selection(node),
              monitor_ref: monitor_ref
            }

          outcome ->
            Process.demonitor(monitor_ref, [:flush])
            finish_restored_child(parent, id, node, sid, outcome)
        end

      nil ->
        child_events = Events.list_session(sid)

        case latest_child_outcome(child_events, :stopped) do
          nil ->
            reason = stopped_reason(node, sid, child_events)
            fail_restoration(parent, id, node, sid, reason)

          outcome ->
            finish_restored_child(parent, id, node, sid, outcome)
        end
    end
  end

  defp stopped_reason(node, sid, child_events) do
    with {:ok, workspace} <- Workspaces.preview_restoration(sid, child_events),
         :ok <- validate_workspace_lineage(node, workspace) do
      :child_session_not_running
    else
      {:error, reason} -> reason
    end
  end

  @doc "Confirms a restored workspace still matches the recorded child lineage."
  @spec validate_workspace_lineage(map(), Workspace.t()) :: :ok | {:error, term()}
  def validate_workspace_lineage(node, %Workspace{} = workspace) do
    lineage =
      node.lifecycle
      |> Enum.find(fn event -> is_map(event["workspace_lineage"]) end)
      |> case do
        nil -> nil
        event -> event["workspace_lineage"]["child"]
      end

    if lineage && lineage["session_id"] == workspace.session_id &&
         lineage["path"] == workspace.path && lineage["kind"] == to_string(workspace.kind) &&
         lineage["project_id"] == workspace.project_id do
      :ok
    else
      {:error, :delegation_workspace_lineage_mismatch}
    end
  end

  defp finish_restored_child(parent, id, node, sid, {status, event}, cancel_opts \\ []) do
    context = context(parent, id, node)

    {:ok, context} =
      case status do
        :completed ->
          DelegationEvents.completed(context, %{
            child: %{session_id: sid},
            child_event_id: event.event_id,
            result: bounded(event.payload),
            restored: true
          })

        :cancelled ->
          DelegationEvents.cancelled(
            context,
            %{
              child: %{session_id: sid},
              child_event_id: event.event_id,
              reason: "child_session_cancelled",
              restored: true
            },
            cancel_opts
          )

        :failed ->
          DelegationEvents.failed(context, %{
            child: %{session_id: sid},
            child_event_id: event.event_id,
            partial_result: bounded(event.payload),
            reason: "child_session_failed",
            retry: "explicit_new_delegation_required",
            restored: true
          })
      end

    Events.unsubscribe_session(sid)

    %{
      session_id: sid,
      context: context,
      status: status,
      selection: restored_selection(node),
      monitor_ref: nil
    }
  end

  defp fail_restoration(parent, id, node, sid, reason) do
    {:ok, context} =
      DelegationEvents.failed(context(parent, id, node), %{
        child: %{session_id: sid},
        reason: "live_child_restore_failed",
        restore_error: inspect(reason),
        retry: "explicit_new_delegation_required",
        restored: true
      })

    Events.unsubscribe_session(sid)

    %{
      session_id: sid,
      context: context,
      status: :failed,
      selection: restored_selection(node),
      monitor_ref: nil
    }
  end

  defp fail_child_context(child, reason) do
    {:ok, context} =
      DelegationEvents.failed(child.context, %{
        child: %{session_id: child.session_id},
        reason: "live_child_observation_failed",
        restore_error: inspect(reason),
        retry: "explicit_new_delegation_required"
      })

    Events.unsubscribe_session(child.session_id)
    %{child | context: context, status: :failed, monitor_ref: nil}
  end

  defp restored_selection(node), do: get_in(node.selection || %{}, ["effective"]) || %{}
end
