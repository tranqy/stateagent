defmodule Stateagent.Delegation.Events do
  @moduledoc """
  The append-only delegation protocol.

  This module owns only the observable contract, not child execution. Callers
  emit events in this order: `requested`, one or more `candidate_evaluated`,
  `selected`, optional `user_decided`, then lifecycle events. Every event after
  `requested` is caused by the immediately preceding delegation event. The
  `fold/1` projection is deliberately pure so a persisted event log restores a
  routing decision and delegation tree without a running child process.
  """

  alias Stateagent.Delegation.Router
  alias Stateagent.Events
  alias Stateagent.Redaction

  @terminal ~w(delegation.cancelled delegation.failed delegation.completed)

  @type context :: %{
          session_id: String.t(),
          delegation_id: String.t(),
          causation_id: String.t(),
          correlation_id: String.t()
        }

  @doc "Starts a delegation and records the requested public harness/model IDs."
  def requested(session_id, attrs, opts \\ []) when is_map(attrs) do
    delegation_id =
      Map.get(attrs, :delegation_id) || Map.get(attrs, "delegation_id") || Ecto.UUID.generate()

    correlation_id = Keyword.get(opts, :correlation_id, Ecto.UUID.generate())

    payload = %{
      "schema_version" => 1,
      "delegation_id" => delegation_id,
      "parent" => stringify(Map.get(attrs, :parent, Map.get(attrs, "parent", %{}))),
      "child" => stringify(Map.get(attrs, :child, Map.get(attrs, "child", %{}))),
      "requested" => stringify(Map.get(attrs, :requested, Map.get(attrs, "requested", %{}))),
      "policy_source" =>
        stringify(Map.get(attrs, :policy_source, Map.get(attrs, "policy_source", %{}))),
      "limits" => stringify(Map.get(attrs, :limits, Map.get(attrs, "limits", %{}))),
      "persona" => stringify(Map.get(attrs, :persona, Map.get(attrs, "persona"))),
      "rationale" => stringify(Map.get(attrs, :rationale, Map.get(attrs, "rationale", %{})))
    }

    with {:ok, event} <- emit(session_id, "delegation.requested", payload, opts, correlation_id) do
      {:ok,
       %{
         session_id: session_id,
         delegation_id: delegation_id,
         causation_id: event.event_id,
         correlation_id: correlation_id
       }}
    end
  end

  @doc "Records one Router candidate evaluation verbatim in public normalized form."
  def candidate_evaluated(context, evaluation, opts \\ [])
      when is_map(context) and is_map(evaluation),
      do:
        advance(
          context,
          "delegation.candidate_evaluated",
          %{"candidate" => stringify(evaluation)},
          opts
        )

  @doc "Records Router.select/4's result; selection is never reimplemented here."
  def selected(
        context,
        %{outcome: outcome, selection: selection, candidates: candidates, rationale: rationale},
        opts \\ []
      ) do
    payload =
      %{
        "outcome" => to_string(outcome),
        "effective" => stringify(selection),
        "rationale" => stringify(rationale),
        "candidate_count" => length(candidates)
      }
      |> maybe_put("policy_source", Keyword.get(opts, :policy_source))

    advance(context, "delegation.selected", payload, opts)
  end

  @doc "Convenience that calls Router.select/4 and emits its complete evaluation and result."
  def route(context, profiles, requirements, preferences \\ [], opts \\ []) do
    router_opts = Keyword.get(opts, :router_opts, [])

    with {:ok, result} <- Router.select(profiles, requirements, preferences, router_opts),
         {:ok, context} <- emit_candidates(context, result.candidates, opts),
         {:ok, context} <- selected(context, result, opts) do
      {:ok, result, context}
    end
  end

  @doc "Routes from one immutable effective-policy snapshot and records its provenance."
  def route_effective(context, profiles, requirements, policy, opts \\ []) do
    router_opts = Keyword.get(opts, :router_opts, [])

    with {:ok, result} <- Router.select_effective(profiles, requirements, policy, router_opts),
         {:ok, context} <- emit_candidates(context, result.candidates, opts),
         {:ok, context} <- selected(context, result, opts) do
      {:ok, result, context}
    end
  end

  def user_decided(context, decision, opts \\ []) when is_map(decision),
    do: advance(context, "delegation.user_decided", %{"decision" => stringify(decision)}, opts)

  @doc "Records that a launch waits for an operator to acknowledge the attached context."
  def acknowledgement_required(context, attrs, opts \\ []) when is_map(attrs),
    do: advance(context, "delegation.acknowledgement_required", stringify(attrs), opts)

  def launched(context, attrs \\ %{}, opts \\ []),
    do: lifecycle(context, "delegation.launched", attrs, opts)

  def progressed(context, attrs \\ %{}, opts \\ []),
    do: lifecycle(context, "delegation.progressed", attrs, opts)

  def continued(context, attrs \\ %{}, opts \\ []),
    do: lifecycle(context, "delegation.continued", attrs, opts)

  def cancelled(context, attrs \\ %{}, opts \\ []),
    do: lifecycle(context, "delegation.cancelled", attrs, opts)

  def failed(context, attrs \\ %{}, opts \\ []),
    do: lifecycle(context, "delegation.failed", attrs, opts)

  def completed(context, attrs \\ %{}, opts \\ []),
    do: lifecycle(context, "delegation.completed", attrs, opts)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, stringify(value))

  @doc "Purely restores delegation nodes, their routing choice, and terminal state."
  def fold(events) when is_list(events) do
    events
    |> Enum.reduce(%{delegations: %{}, roots: []}, fn event, state ->
      apply_event(state, event)
    end)
    |> finish()
  end

  @doc "Folds one event into the fold state (`fold/1`'s incremental form)."
  def apply_event(state, event), do: do_apply_event(state, event)

  @doc "Completes the fold state (computes the root delegation ids)."
  def finish(%{delegations: delegations} = state) do
    roots =
      delegations
      |> Map.values()
      |> Enum.reject(&Map.has_key?(delegations, &1.parent_delegation_id))
      |> Enum.map(& &1.id)
      |> Enum.sort()

    %{state | roots: roots}
  end

  defp emit_candidates(context, candidates, opts) do
    Enum.reduce_while(candidates, {:ok, context}, fn candidate, {:ok, current} ->
      case candidate_evaluated(current, candidate, opts) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp lifecycle(context, type, attrs, opts) when is_map(attrs) do
    raw = Map.get(attrs, :raw, Map.get(attrs, "raw"))

    payload =
      attrs
      |> stringify()
      |> Map.delete("raw")
      |> Map.put("details", Map.get(stringify(attrs), "details", %{}))

    payload =
      if is_nil(raw),
        do: payload,
        else:
          Map.put(payload, "adapter_wire", %{"visibility" => "operator", "raw" => redact(raw)})

    advance(context, type, payload, opts)
  end

  defp advance(context, type, payload, opts) do
    payload =
      Map.merge(%{"schema_version" => 1, "delegation_id" => context.delegation_id}, payload)

    with {:ok, event} <-
           emit(
             context.session_id,
             type,
             payload,
             Keyword.put_new(opts, :causation_id, context.causation_id),
             context.correlation_id
           ) do
      {:ok, %{context | causation_id: event.event_id}}
    end
  end

  defp emit(session_id, type, payload, opts, correlation_id) do
    Events.emit(session_id, type, payload,
      provenance:
        Keyword.get(
          opts,
          :provenance,
          Events.provenance(:harness, "delegation", initiated_by: Events.actor(:user, "operator"))
        ),
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: correlation_id
    )
  end

  defp do_apply_event(
         state,
         %{type: "delegation.requested", payload: %{"delegation_id" => id} = payload} = event
       ) do
    node = %{
      id: id,
      parent: payload["parent"],
      parent_delegation_id: payload["parent"] && payload["parent"]["delegation_id"],
      child: payload["child"],
      requested: payload["requested"],
      policy_source: payload["policy_source"],
      limits: payload["limits"] || %{},
      persona: payload["persona"],
      rationale: payload["rationale"],
      candidates: [],
      selection: nil,
      decision: nil,
      acknowledgement: nil,
      lifecycle: [],
      status: :requested,
      event_id: event.event_id,
      last_event_id: event.event_id,
      correlation_id: event.correlation_id
    }

    %{state | delegations: Map.put(state.delegations, id, node)}
  end

  defp do_apply_event(state, %{type: type, payload: %{"delegation_id" => id} = payload} = event)
       when type in [
              "delegation.candidate_evaluated",
              "delegation.selected",
              "delegation.user_decided",
              "delegation.acknowledgement_required",
              "delegation.launched",
              "delegation.progressed",
              "delegation.continued" | @terminal
            ] do
    # A lifecycle event whose `requested` is missing names no node; ignore it
    # rather than folding a nil node into the tree.
    case state.delegations do
      %{^id => node} ->
        %{
          state
          | delegations: Map.put(state.delegations, id, update_node(node, type, payload, event))
        }

      _unknown ->
        state
    end
  end

  defp do_apply_event(state, _event), do: state

  defp update_node(node, "delegation.candidate_evaluated", payload, event),
    do: %{
      node
      | candidates: node.candidates ++ [payload["candidate"]],
        last_event_id: event.event_id
    }

  defp update_node(node, "delegation.selected", payload, event),
    do: %{
      node
      | selection: Map.take(payload, ["outcome", "effective", "rationale", "candidate_count"]),
        status: :selected,
        last_event_id: event.event_id
    }

  defp update_node(node, "delegation.acknowledgement_required", payload, event),
    do: %{
      node
      | acknowledgement: %{
          event_id: event.event_id,
          context: payload["acknowledgement"],
          selection: recorded_selection(payload["selection"]),
          permission_mode: payload["permission_mode"],
          decision: nil
        },
        status: :awaiting_acknowledgement,
        last_event_id: event.event_id
    }

  # Kept apart from `decision`, which is the ask-first harness choice: one
  # delegation can carry both.
  defp update_node(
         %{acknowledgement: %{} = acknowledgement} = node,
         "delegation.user_decided",
         %{"decision" => %{"kind" => "permission_acknowledgement"} = decision},
         event
       ),
       do: %{
         node
         | acknowledgement: %{acknowledgement | decision: decision},
           status: :decided,
           last_event_id: event.event_id
       }

  defp update_node(node, "delegation.user_decided", payload, event),
    do: %{
      node
      | decision: payload["decision"],
        status: :decided,
        last_event_id: event.event_id
    }

  defp update_node(node, type, payload, event) do
    status = terminal_status(type, node.status)

    child = Map.merge(node.child || %{}, Map.get(payload, "child", %{}))

    %{
      node
      | child: child,
        lifecycle: node.lifecycle ++ [Map.put(payload, "event_id", event.event_id)],
        status: status,
        last_event_id: event.event_id
    }
  end

  defp recorded_selection(selection) do
    base = %{harness_id: selection["harness_id"], model_id: selection["model_id"]}

    case selection["permission_mode_id"] do
      nil -> base
      id -> Map.put(base, :permission_mode_id, id)
    end
  end

  defp stringify(nil), do: nil

  defp stringify(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), stringify(item)} end)

  defp stringify(value) when is_list(value), do: Enum.map(value, &stringify/1)
  defp stringify(value) when is_boolean(value), do: value
  defp stringify(value) when is_atom(value), do: to_string(value)
  defp stringify(value), do: value
  defp terminal_status("delegation.cancelled", _status), do: :cancelled
  defp terminal_status("delegation.failed", _status), do: :failed
  defp terminal_status("delegation.completed", _status), do: :completed

  defp terminal_status(type, _status)
       when type in ~w(delegation.launched delegation.progressed delegation.continued),
       do: :running

  defp terminal_status(_type, status), do: status

  # Secret classification is delegated to the one unified redaction module;
  # stringify first so nested native terms are JSON-encodable before redaction.
  defp redact(value), do: value |> stringify() |> Redaction.redact()
end
