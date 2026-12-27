defmodule Stateagent.Tools.Delegation do
  @moduledoc """
  Provider-neutral delegation tools. They validate and record intent, route it,
  and hand selected work to the harness-owned delegation lifecycle.

  A dispatch may narrow the tree's budget and depth via optional `max_budget`
  and `max_depth` fields. A request is valid only at or below the
  operator-configured `delegation_limits` ceiling, which stays authoritative;
  the reservation carries the narrowed limits and emits them in
  `delegation.requested`. The tool is permission-gated (`requires_approval?`),
  so the operator approves every narrowing request.
  """
  @behaviour Stateagent.Tool
  alias Stateagent.Agent.SessionStart
  alias Stateagent.Delegation.{Budget, Events, Lifecycle, Policy, TaskRequirements}
  alias Stateagent.Events, as: Spine

  @awaiting_operator "Waiting for the operator: the child has not started. Its permission mode needs " <>
                       "an operator to approve the exact workspace and access in the Observatory. " <>
                       "This cannot be approved with a tool; check delegation_status later or cancel."

  @impl true
  def name, do: "delegate"
  @impl true
  def description, do: "Delegate bounded work to a compatible harness."
  @impl true
  def parameters, do: dispatch_schema()
  @impl true
  def requires_approval?, do: true

  @impl true
  def run(input, context) when is_map(input) do
    case Map.get(input, "action", action_for(Keyword.get(context, :tool_name))) do
      "dispatch" -> dispatch(input, context)
      "status" -> inspect_node(input, context, :status)
      "decide" -> decide(input, context)
      "cancel" -> cancel(input, context)
      "result" -> inspect_node(input, context, :result)
      _ -> failure("invalid_action", "action must be dispatch, decide, status, cancel, or result")
    end
  end

  def run(_, _), do: failure("invalid_input", "delegation input must be an object")

  def definitions do
    [
      %{
        "name" => "delegate",
        "description" => description(),
        "input_schema" => dispatch_schema()
      },
      %{
        "name" => "delegation_decide",
        "description" =>
          "Approve one recorded ask-first candidate or reject the pending delegation.",
        "input_schema" => decision_schema()
      },
      %{
        "name" => "delegation_status",
        "description" => "Inspect a delegation by stable identity.",
        "input_schema" => id_schema()
      },
      %{
        "name" => "delegation_cancel",
        "description" => "Cancel a pending or running delegation.",
        "input_schema" => id_schema()
      },
      %{
        "name" => "delegation_result",
        "description" => "Read the bounded result of a completed child delegation.",
        "input_schema" => id_schema()
      }
    ]
  end

  defp dispatch(input, context) do
    delegation_id = Ecto.UUID.generate()

    with {:ok, request} <- valid_request(input),
         {:ok, narrow} <- budget_request(request),
         {:ok, ceiling} <- effective_ceiling(context),
         :ok <- within_ceiling(narrow, ceiling),
         {:ok, requirements} <- TaskRequirements.new(request.requirements),
         {:ok, profiles, models} <- candidates(context, request),
         {:ok, inherited_opts} <- inherited_opts(context),
         {:ok, policy} <-
           Policy.load(
             session(context),
             Keyword.get(context, :workspace),
             delegation_id,
             Keyword.get(context, :delegation_preferences, []),
             profiles,
             persona_scope_id(context)
           ),
         {:ok, limits} <-
           Lifecycle.reserve(
             session(context),
             delegation_id,
             narrowed_limits(ceiling, narrow),
             inherited_opts,
             durable_ledger(context)
           ),
         {:ok, delegation} <-
           requested(context, delegation_id, request, policy, limits, inherited_opts),
         {:ok, route, delegation} <-
           Events.route_effective(
             delegation,
             profiles,
             requirements,
             policy.effective,
             router_opts: [models: models, permission_mode_id: request.permission_mode_id],
             policy_source: policy.source,
             provenance: provenance()
           ),
         {:ok, child} <- launch(route, delegation, context) do
      success(
        %{
          delegation_id: delegation.delegation_id,
          lifecycle: Atom.to_string(child.status),
          child: child,
          routing: route
        }
        |> explain(child.status)
      )
    else
      {:error, :invalid_requirements} ->
        failure("invalid_requirements", "routing_requirements are invalid")

      {:error, {:invalid_input, detail}} ->
        failure("invalid_input", detail)

      {:error, :invalid_input} ->
        failure(
          "invalid_input",
          "objective, context, constraints, expected_output, and a valid requirements object are required"
        )

      {:error, {:invalid_requirements, _, _}} ->
        failure("invalid_requirements", "routing_requirements are invalid")

      {:error, reason} ->
        failure("routing_failure", inspect(reason))

      {:limit, reason} ->
        failure("delegation_limit", reason)
    end
  end

  defp inspect_node(%{"delegation_id" => id}, context, kind) do
    case node(id, context) do
      nil ->
        failure("not_found", "unknown delegation_id")

      value ->
        payload = %{
          delegation_id: id,
          status: Atom.to_string(value.status),
          lifecycle: value.lifecycle
        }

        payload =
          if kind == :result and value.status != :completed,
            do: Map.put(payload, :result_status, "lifecycle_pending"),
            else: Map.put(payload, :result, lifecycle_result(value.lifecycle))

        payload |> explain(value.status) |> success()
    end
  end

  defp inspect_node(_, _, _), do: failure("invalid_input", "delegation_id is required")

  defp decide(%{"delegation_id" => id, "decision" => "reject"}, context) do
    decide_lifecycle(id, :reject, nil, context)
  end

  defp decide(
         %{"delegation_id" => id, "decision" => "approve", "harness_id" => harness_id} = input,
         context
       )
       when is_binary(harness_id) do
    selection =
      %{harness_id: harness_id, model_id: Map.get(input, "model_id")}
      |> maybe_put(:permission_mode_id, Map.get(input, "permission_mode_id"))

    decide_lifecycle(id, :approve, selection, context)
  end

  defp decide(_, _),
    do: failure("invalid_input", "delegation_id, decision, and an approved harness are required")

  defp decide_lifecycle(id, decision, selection, context) do
    case Lifecycle.decide(session(context), id, decision, selection,
           workspace: Keyword.get(context, :workspace),
           runner_lookup:
             Keyword.get(context, :delegation_runner_lookup, &Stateagent.Runner.Catalog.fetch/1),
           test_pid: Keyword.get(context, :test_pid)
         ) do
      {:ok, child} ->
        %{delegation_id: id, status: Atom.to_string(child.status), child: child}
        |> explain(child.status)
        |> success()

      {:error, :operator_acknowledgement_required} ->
        failure("decision_rejected", @awaiting_operator)

      {:error, reason} ->
        failure("decision_rejected", reason_text(reason))
    end
  end

  defp cancel(%{"delegation_id" => id}, context) do
    case Lifecycle.cancel(session(context), id, provenance: provenance()) do
      {:ok, child} ->
        success(%{delegation_id: id, status: Atom.to_string(child.status), child: child})

      {:error, :not_found} ->
        failure("not_found", "unknown delegation_id")

      {:error, reason} ->
        failure(
          "cancel_unconfirmed",
          "the child may still be running: #{reason_text(reason)}"
        )
    end
  end

  defp cancel(_, _), do: failure("invalid_input", "delegation_id is required")

  defp valid_request(input) do
    routing_requirements = Map.get(input, "routing_requirements", %{})

    if Enum.all?(
         ~w(objective context constraints expected_output),
         &(is_binary(input[&1]) and String.trim(input[&1]) != "")
       ) and is_map(routing_requirements) and
         Enum.all?(Map.keys(routing_requirements), &(&1 in ["hard", "soft"])) do
      {:ok,
       %{
         objective: input["objective"],
         context: input["context"],
         constraints: input["constraints"],
         expected_output: input["expected_output"],
         requirements: requirements(routing_requirements),
         harness_id: input["harness_id"],
         model_id: input["model_id"],
         permission_mode_id: input["permission_mode_id"],
         max_budget: input["max_budget"],
         max_depth: input["max_depth"]
       }}
    else
      if is_map(routing_requirements),
        do: {:error, :invalid_requirements},
        else: {:error, :invalid_input}
    end
  end

  # Validates the optional narrowing request so only well-formed integers
  # reach the ceiling comparison.
  defp budget_request(request) do
    with {:ok, budget} <- requested_integer(Map.get(request, :max_budget), "max_budget", 1),
         {:ok, depth} <- requested_integer(Map.get(request, :max_depth), "max_depth", 0) do
      {:ok, %{max_budget: budget, max_depth: depth}}
    end
  end

  defp requested_integer(nil, _field, _minimum), do: {:ok, nil}

  defp requested_integer(value, _field, minimum) when is_integer(value) and value >= minimum,
    do: {:ok, value}

  defp requested_integer(value, field, minimum),
    do:
      {:error,
       {:invalid_input,
        "#{field} must be an integer #{if(minimum == 0, do: ">= 0", else: ">= 1")}, got: #{inspect(value)}"}}

  # The operator-configured ceiling, normalized exactly as the reservation
  # would normalize it (defaults max_depth 1, max_budget 1 when unset).
  defp effective_ceiling(context),
    do: Budget.normalize_limits(session(context), Keyword.get(context, :delegation_limits, %{}))

  defp within_ceiling(narrow, ceiling) do
    with :ok <-
           at_or_below(Map.get(narrow, :max_budget), ceiling.max_budget, "max_budget"),
         :ok <- at_or_below(Map.get(narrow, :max_depth), ceiling.max_depth, "max_depth") do
      :ok
    end
  end

  defp at_or_below(nil, _ceiling, _field), do: :ok

  defp at_or_below(request, ceiling, _field) when request <= ceiling, do: :ok

  defp at_or_below(request, ceiling, field),
    do: {:limit, "requested #{field} #{request} exceeds the delegation ceiling of #{ceiling}"}

  defp narrowed_limits(ceiling, narrow),
    do:
      ceiling
      |> maybe_put(:max_budget, Map.get(narrow, :max_budget))
      |> maybe_put(:max_depth, Map.get(narrow, :max_depth))

  defp requirements(raw) do
    Map.new(raw, fn {key, value} -> {known_requirement(key), constraint(value)} end)
  end

  defp constraint(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {known_requirement(key), constraint(value)} end)

  defp constraint(list) when is_list(list), do: Enum.map(list, &constraint/1)
  defp constraint(value) when is_binary(value), do: known_requirement(value)
  defp constraint(value), do: value

  defp known_requirement(value)
       when value in [
              "hard",
              "soft",
              "tools",
              "task_categories",
              "model_features",
              "context",
              "workspace",
              "permissions",
              "continuation",
              "concurrency",
              "shell",
              "files",
              "supported"
            ],
       do: String.to_existing_atom(value)

  defp known_requirement(value), do: value

  defp candidates(_context, %{harness_id: nil} = request)
       when not is_nil(request.model_id) or not is_nil(request.permission_mode_id),
       do: {:error, :selection_requires_harness}

  defp candidates(context, request) do
    profiles = Keyword.get(context, :delegation_profiles, [])

    profiles =
      if request.harness_id,
        do: Enum.filter(profiles, &(&1.identity.id == request.harness_id)),
        else: profiles

    profiles =
      if request.permission_mode_id,
        do: Enum.map(profiles, &restrict_permission_mode(&1, request.permission_mode_id)),
        else: profiles

    models = Keyword.get(context, :delegation_models, %{})

    cond do
      request.harness_id && profiles == [] ->
        {:error, :unknown_harness}

      request.permission_mode_id &&
          not Enum.any?(profiles, &permission_mode?(&1, request.permission_mode_id)) ->
        {:error, :unknown_permission_mode}

      request.harness_id && request.model_id &&
          request.model_id not in Map.get(models, request.harness_id, []) ->
        {:error, :unknown_model}

      request.harness_id && request.model_id ->
        {:ok, profiles, Map.put(models, request.harness_id, [request.model_id])}

      true ->
        {:ok, profiles, models}
    end
  end

  defp permission_mode?(profile, permission_mode_id) do
    modes = Map.get(profile.permissions, :modes) || Map.get(profile.permissions, "modes") || []
    Enum.any?(modes, &((Map.get(&1, :id) || Map.get(&1, "id")) == permission_mode_id))
  end

  defp restrict_permission_mode(profile, permission_mode_id) do
    key = if Map.has_key?(profile.permissions, :modes), do: :modes, else: "modes"
    modes = Map.get(profile.permissions, key, [])

    selected =
      Enum.filter(modes, &((Map.get(&1, :id) || Map.get(&1, "id")) == permission_mode_id))

    %{profile | permissions: Map.put(profile.permissions, key, selected)}
  end

  defp requested(context, delegation_id, request, policy, limits, inherited_opts) do
    parent =
      %{session_id: session(context)}
      |> maybe_put(:delegation_id, limits.parent_delegation_id)

    result =
      Events.requested(
        session(context),
        %{
          parent: parent,
          delegation_id: delegation_id,
          child: %{},
          requested: Map.take(request, [:objective, :context, :constraints, :expected_output]),
          policy_source: policy.source,
          limits: limits,
          persona: Keyword.get(inherited_opts, :persona_snapshot),
          rationale: %{routing_requirements: request.requirements}
        },
        provenance: provenance()
      )

    case result do
      {:ok, _} -> Lifecycle.commit(session(context), delegation_id)
      {:error, _} -> Lifecycle.release(session(context), delegation_id)
    end

    result
  end

  defp durable_ledger(context) do
    limits = Keyword.get(context, :delegation_limits, %{})

    tree_id =
      Map.get(limits, :tree_id) || Map.get(limits, "tree_id") || "session:" <> session(context)

    # Before the query: see `Budget.reconcile/3`.
    read_at = System.monotonic_time()

    ledger =
      Spine.list_delegation_tree_requests(tree_id)
      |> Enum.map(fn event ->
        %{
          id: event.payload["delegation_id"],
          parent: event.session_id,
          limits: event.payload["limits"],
          inherited_opts: recorded_inherited_opts(event.payload)
        }
      end)

    {ledger, read_at}
  end

  defp node(id, context), do: Events.fold(Spine.list_session(session(context))).delegations[id]

  # The parent session has already resolved and snapshotted its persona. The
  # reservation copies that immutable value instead of consulting the mutable
  # persona row. Child permission selection remains a routing decision, and
  # persona tool constraints are deliberately out of scope for children in v1.
  defp inherited_opts(context) do
    opts = [
      delegation_profiles: Keyword.get(context, :delegation_profiles, []),
      delegation_models: Keyword.get(context, :delegation_models, %{}),
      delegation_capability_evidence: Keyword.get(context, :delegation_capability_evidence)
    ]

    case Keyword.get(context, :persona_snapshot) do
      nil ->
        {:ok, opts}

      snapshot ->
        with {:ok, snapshot} <- SessionStart.restore_persona(snapshot) do
          child_snapshot =
            snapshot
            |> Map.put("permission_mode_id", nil)
            |> Map.put("tool_allowlist", [])

          {:ok, Keyword.put(opts, :persona_snapshot, child_snapshot)}
        end
    end
  end

  defp recorded_inherited_opts(%{"persona" => persona}) when is_map(persona),
    do: [persona_snapshot: persona]

  defp recorded_inherited_opts(_payload), do: []

  defp launch(%{outcome: :selected, selection: selection}, delegation, context) do
    lookup = Keyword.get(context, :delegation_runner_lookup, &Stateagent.Runner.Catalog.fetch/1)

    case lookup.(selection.harness_id) do
      :error ->
        {:ok, %{session_id: nil, status: :pending, selection: selection}}

      {:error, :unknown_harness} ->
        {:ok, %{session_id: nil, status: :pending, selection: selection}}

      _ ->
        Lifecycle.launch(delegation, selection,
          workspace: Keyword.get(context, :workspace),
          runner_lookup: lookup,
          test_pid: Keyword.get(context, :test_pid),
          delegation_profiles: Keyword.get(context, :delegation_profiles, []),
          delegation_models: Keyword.get(context, :delegation_models, %{}),
          delegation_capability_evidence: Keyword.get(context, :delegation_capability_evidence)
        )
    end
  end

  defp launch(_route, delegation, _context),
    do:
      {:ok,
       %{session_id: nil, status: :pending, selection: %{delegation_id: delegation.delegation_id}}}

  defp lifecycle_result(lifecycle) do
    lifecycle
    |> Enum.reverse()
    |> Enum.find_value(%{}, &Map.get(&1, "result"))
  end

  defp session(context), do: Keyword.fetch!(context, :session_id)

  defp persona_scope_id(context) do
    case Keyword.get(context, :persona_snapshot) do
      %{"id" => id} when is_integer(id) -> Integer.to_string(id)
      %{"id" => id} when is_binary(id) and id != "" -> id
      _snapshot -> nil
    end
  end

  defp action_for("delegation_status"), do: "status"
  defp action_for("delegation_decide"), do: "decide"
  defp action_for("delegation_cancel"), do: "cancel"
  defp action_for("delegation_result"), do: "result"
  defp action_for(_), do: "dispatch"

  defp provenance,
    do:
      Spine.provenance(:tool, "delegate",
        initiated_by: Spine.actor(:agent, "model"),
        runner: Spine.actor(:runner, "native")
      )

  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason), do: inspect(reason)

  # The model must not read an accepted request as work that has started.
  defp explain(payload, :awaiting_acknowledgement),
    do: Map.put(payload, :message, @awaiting_operator)

  defp explain(payload, _status), do: payload

  defp success(payload), do: {:ok, Jason.encode!(Map.put(payload, :ok, true))}

  defp failure(code, detail),
    do: {:error, Jason.encode!(%{ok: false, code: code, detail: detail})}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp dispatch_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "action" => %{"type" => "string"},
        "objective" => %{"type" => "string"},
        "context" => %{"type" => "string"},
        "constraints" => %{"type" => "string"},
        "expected_output" => %{"type" => "string"},
        "routing_requirements" => %{"type" => "object"},
        "harness_id" => %{"type" => "string"},
        "model_id" => %{"type" => "string"},
        "permission_mode_id" => %{"type" => "string"},
        "delegation_id" => %{"type" => "string"},
        "max_budget" => %{
          "type" => "integer",
          "minimum" => 1,
          "description" =>
            "Optional narrower budget for this dispatch's delegation tree; every dispatch in the tree must request the same value. Valid only at or below the operator-configured ceiling; requests above it are rejected."
        },
        "max_depth" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" =>
            "Optional narrower maximum delegation depth for this dispatch's subtree. Valid only at or below the operator-configured ceiling; requests above it are rejected."
        }
      },
      "required" => ["objective", "context", "constraints", "expected_output"]
    }

  defp id_schema,
    do: %{
      "type" => "object",
      "properties" => %{"delegation_id" => %{"type" => "string"}},
      "required" => ["delegation_id"]
    }

  defp decision_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "delegation_id" => %{"type" => "string"},
        "decision" => %{"type" => "string", "enum" => ["approve", "reject"]},
        "harness_id" => %{"type" => "string"},
        "model_id" => %{"type" => ["string", "null"]},
        "permission_mode_id" => %{"type" => ["string", "null"]}
      },
      "required" => ["delegation_id", "decision"]
    }
end
