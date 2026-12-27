defmodule Stateagent.Delegation.Lifecycle do
  @moduledoc """
  Supervises delegated child sessions without exposing adapter process handles.

  The event log is authoritative: this process is only a live convenience and
  can be rebuilt after a crash. A launch is never retried here; callers must
  make a new, explicit delegation when they want duplicate work.
  """
  use GenServer

  alias Stateagent.{Agent, Events, Selections, Workspaces}
  alias Stateagent.Agent.Session
  alias Stateagent.Delegation.Budget
  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Delegation.Restore
  alias Stateagent.Runner.{Catalog, SelectionPolicy}
  alias Stateagent.Workspaces.Workspace

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Explicit call budgets: launch/decide cover the child session's full
  # start (capability probes included, ~seconds); cancel covers the child
  # session's cancel sequence (its grace window plus kill/reap — a timeout
  # here is data, the cancel itself keeps running). A caller whose budget
  # expires gets {:error, :timeout} instead of an :exit.
  @command_call_timeout_ms 15_000
  @launch_call_timeout_ms 60_000
  @cancel_call_timeout_ms 60_000

  @settled [:completed, :failed, :cancelled]

  @spec launch(DelegationEvents.context(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def launch(context, selection, opts \\ []),
    do: call({:launch, context, selection, opts}, @launch_call_timeout_ms)

  @doc """
  Cancels a delegation and reports the state it actually settled in.

  An in-flight launch is cancelled as soon as its child exists, and a child
  this process does not know about is found through the event log. `{:ok, child}`
  carries the settled status, which is not `:cancelled` when the child finished
  or failed first. `{:error, {:cancel_unconfirmed, reason}}` means the child may
  still be running. `opts[:provenance]` says who asked, and is recorded with the
  cancellation. The first request is the one recorded when several wait for the
  same launch.
  """
  @spec cancel(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def cancel(parent_session_id, delegation_id, opts \\ []),
    do: call({:cancel, parent_session_id, delegation_id, opts}, @cancel_call_timeout_ms)

  @doc "Records one operator decision for a pending ask-first route and launches accepted work."
  def decide(parent_session_id, delegation_id, decision, selection \\ nil, opts \\ []),
    do:
      call(
        {:decide, parent_session_id, delegation_id, decision, selection, opts},
        @launch_call_timeout_ms
      )

  @doc """
  Records the operator's answer to one `delegation.acknowledgement_required`
  event and launches approved work.

  `event_id` names the exact request the operator was shown: only the latest,
  still-pending one is accepted. The recorded context is handed to the admission
  check unchanged; if it no longer matches, a new request is recorded instead of
  launching. `operator` is the server-verified identity, and is mandatory.
  """
  @spec acknowledge(
          String.t(),
          String.t(),
          String.t(),
          :approve | :reject,
          String.t() | nil,
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def acknowledge(parent_session_id, delegation_id, event_id, decision, operator, opts \\ [])

  def acknowledge(parent_session_id, delegation_id, event_id, decision, operator, opts)
      when decision in [:approve, :reject] and is_binary(operator) and operator != "",
      do:
        call(
          {:acknowledge, parent_session_id, delegation_id, event_id, decision, operator, opts},
          @launch_call_timeout_ms
        )

  def acknowledge(_parent, _id, _event_id, decision, _operator, _opts)
      when decision in [:approve, :reject],
      do: {:error, :operator_identity_required}

  def restore(parent_session_id),
    do: call({:restore, parent_session_id}, @command_call_timeout_ms)

  @doc "Continues an attached delegated child through the normal Session permission boundary."
  def continue(parent_session_id, delegation_id, message) when is_binary(message),
    do: call({:continue, parent_session_id, delegation_id, message}, @command_call_timeout_ms)

  @doc "Atomically reserves one immutable unit in a delegation tree."
  def reserve(
        parent_session_id,
        delegation_id,
        limits,
        inherited_opts \\ [],
        ledger \\ {[], System.monotonic_time()}
      ) do
    call(
      {:reserve, parent_session_id, delegation_id, limits, inherited_opts, ledger},
      @command_call_timeout_ms
    )
  end

  def commit(parent_session_id, delegation_id),
    do: call({:commit, parent_session_id, delegation_id}, @command_call_timeout_ms)

  @doc "Releases a reservation only when delegation.requested could not be persisted."
  def release(parent_session_id, delegation_id),
    do: call({:release, parent_session_id, delegation_id}, @command_call_timeout_ms)

  defp call(request, timeout) do
    GenServer.call(__MODULE__, request, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
  end

  @impl true
  def init(_opts), do: {:ok, %{children: %{}, budgets: %{}, launches: %{}}}

  @impl true
  def handle_call({:reserve, parent, id, raw_limits, inherited_opts, ledger}, _from, state) do
    with {:ok, limits} <- Budget.normalize_limits(parent, raw_limits),
         budgets = Budget.reconcile(state.budgets, limits.tree_id, ledger),
         :ok <- Budget.depth_available(limits),
         :ok <- Budget.lineage_valid(budgets, limits),
         {:ok, budget} <- Budget.budget_for(budgets, limits),
         {:ok, budget} <- Budget.reserve(budget, id, parent, limits, inherited_opts) do
      budgets = Map.put(budgets, limits.tree_id, budget)
      {:reply, {:ok, Budget.public_limits(limits)}, %{state | budgets: budgets}}
    else
      {:limit, _reason} = limit -> {:reply, limit, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:commit, parent, id}, _from, state) do
    {:reply, :ok, %{state | budgets: Budget.commit(state.budgets, parent, id)}}
  end

  def handle_call({:release, parent, id}, _from, state) do
    {:reply, :ok, %{state | budgets: Budget.release(state.budgets, parent, id)}}
  end

  # Launches run OFF the call path: `Agent.start_session` includes runner
  # capability probes (~seconds), and running it inside handle_call would
  # block reserve/commit/cancel/decide for the whole node. The fast
  # duplicate checks stay synchronous; the slow start moves to a supervised
  # task that completes via GenServer.reply (the moduledoc's "supervised
  # task + reply" contract). A launch task that crashes is reported like
  # any other launch failure.
  def handle_call({:launch, context, selection, opts}, from, state) do
    begin_launch(state, context, selection, opts, from)
  end

  def handle_call({:cancel, parent, id, opts}, from, state) do
    key = {parent, id}

    case {Map.fetch(state.launches, key), Map.fetch(state.children, key)} do
      # The child may appear at any moment: answer once the launch settles.
      {{:ok, launch}, _child} ->
        cancel_opts = if launch.cancel_from == [], do: opts, else: launch.cancel_opts
        launch = %{launch | cancel_from: [from | launch.cancel_from], cancel_opts: cancel_opts}
        {:noreply, %{state | launches: Map.put(state.launches, key, launch)}}

      {:error, {:ok, child}} ->
        {reply, child} = cancel_child(child, opts)
        {:reply, reply, %{state | children: Map.put(state.children, key, child)}}

      {:error, :error} ->
        cancel_unattached(parent, id, opts, state)
    end
  end

  def handle_call({:continue, parent, id, message}, _from, state) do
    key = {parent, id}

    case Map.fetch(state.children, key) do
      {:ok, %{status: status} = child} when status in [:running, :completed] ->
        case attach_for_continuation(child) do
          {:ok, attached} ->
            {reply, child} = send_continuation(child, attached, message)
            {:reply, reply, %{state | children: Map.put(state.children, key, child)}}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:ok, _child} ->
        {:reply, {:error, :not_running}, state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:decide, parent, id, decision, selection, opts}, from, state) do
    node = delegation_node(parent, id)

    # A candidate without a model may arrive with no model key at all.
    selection = selection && Map.put_new(selection, :model_id, nil)

    with {:ok, node} <- pending_ask_first(node),
         {:ok, selected} <- decision_selection(decision, selection, node),
         context = Restore.context(parent, id, node),
         {:ok, context} <-
           DelegationEvents.user_decided(context, decision_payload(decision, selected),
             provenance: operator_provenance()
           ) do
      case decision do
        :approve ->
          begin_launch(state, context, selected, opts, from)

        :reject ->
          {:ok, _context} =
            DelegationEvents.cancelled(context, %{reason: "operator_rejected_before_launch"},
              provenance: operator_provenance()
            )

          {:reply, {:ok, %{session_id: nil, status: :cancelled, selection: nil}}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:acknowledge, parent, id, event_id, decision, operator, opts}, from, state) do
    node = delegation_node(parent, id)
    provenance = operator_provenance(operator)

    with {:ok, request} <- pending_acknowledgement(node, event_id),
         {:ok, context} <-
           DelegationEvents.user_decided(
             Restore.context(parent, id, node),
             acknowledgement_decision(decision, request, operator),
             provenance: provenance
           ) do
      case decision do
        :approve ->
          opts =
            opts
            |> Keyword.put_new_lazy(:workspace, fn -> parent_workspace(parent) end)
            |> Keyword.put(:permission_acknowledgement, request.context)

          begin_launch(state, context, request.selection, opts, from)

        :reject ->
          {:ok, _context} =
            DelegationEvents.cancelled(context, %{reason: "operator_rejected_before_launch"},
              provenance: provenance
            )

          {:reply, {:ok, %{session_id: nil, status: :cancelled, selection: request.selection}},
           state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:restore, parent}, _from, state) do
    {children, restored} = Restore.children(parent, state.children)
    {:reply, {:ok, Enum.map(restored, &public/1)}, %{state | children: children}}
  end

  @impl true
  def handle_info(
        {:stateagent_event,
         %{session_id: sid, type: "turn.completed", payload: payload, event_id: event_id}},
        state
      ) do
    {children, _} = complete_matching(state.children, sid, payload, event_id)
    {:noreply, %{state | children: children}}
  end

  # A child `error` event is deliberately not handled here. Runners recover from
  # many of them, and one that ends the turn for good also stops the session
  # process, so the monitor's :DOWN settles the child from its event log with
  # the same fold restoration uses (`Restore.latest_child_outcome/2`).
  def handle_info(
        {:stateagent_event, %{session_id: sid, type: type} = event},
        state
      )
      when type in ["turn.started", "turn.paused", "message.user"] do
    children = progress_matching(state.children, sid, event)
    {:noreply, %{state | children: children}}
  end

  # Launch task finished: subscribe to the child, emit delegation.launched,
  # attach, and reply to the parked caller. Subscribe-then-replay (the same
  # discipline as restore): the child's first turn runs concurrently with
  # this handler, so a terminal event may already be in the durable log
  # when the subscription lands — it is folded in below instead of being
  # missed and leaving the child stuck :running forever.
  def handle_info({ref, {:ok, child_id}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case pop_launch(state, ref) do
      nil ->
        {:noreply, state}

      {launch, state} ->
        key = {launch.context.session_id, launch.context.delegation_id}
        Events.subscribe_session(child_id)

        {:ok, next} =
          DelegationEvents.launched(
            launch.context,
            launch_payload(
              launch.context,
              child_id,
              launch.selection,
              Keyword.get(launch.opts, :workspace),
              Keyword.get(launch.opts, :reservation)
            )
          )

        child = attach_child(child_id, next, launch.selection)

        {cancel_reply, child} =
          if launch.cancel_from == [],
            do: {nil, child},
            else: cancel_child(child, launch.cancel_opts)

        GenServer.reply(launch.from, {:ok, public(child)})
        Enum.each(launch.cancel_from, &GenServer.reply(&1, cancel_reply))

        {:noreply, %{state | children: Map.put(state.children, key, child)}}
    end
  end

  # The admission check refused the start until an operator acknowledges the
  # exact context it computed. That is a question, not a failure.
  def handle_info({ref, {:acknowledgement_required, acknowledgement, mode}}, state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case pop_launch(state, ref) do
      nil ->
        {:noreply, state}

      {%{cancel_from: []} = launch, state} ->
        {:ok, _context} =
          DelegationEvents.acknowledgement_required(launch.context, %{
            selection: launch.selection,
            acknowledgement: acknowledgement,
            permission_mode: mode
          })

        GenServer.reply(
          launch.from,
          {:ok,
           %{session_id: nil, status: :awaiting_acknowledgement, selection: launch.selection}}
        )

        {:noreply, state}

      {launch, state} ->
        {:ok, _context} =
          DelegationEvents.cancelled(
            launch.context,
            %{reason: "cancelled_before_launch"},
            requester(launch.cancel_opts)
          )

        reply = {:ok, %{session_id: nil, status: :cancelled, selection: launch.selection}}
        Enum.each([launch.from | launch.cancel_from], &GenServer.reply(&1, reply))
        {:noreply, state}
    end
  end

  # Launch task returned an error (runner unavailable, start_session failed).
  def handle_info({ref, {:error, reason}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case pop_launch(state, ref) do
      nil -> {:noreply, state}
      {launch, state} -> {:noreply, fail_launch(launch, reason, state)}
    end
  end

  # A launch task crashed without a reply; report it as a launch failure.
  # Child-session monitors (the other ref source) fall through to the
  # reconciliation below.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_reference(ref) do
    case pop_launch(state, ref) do
      nil ->
        children =
          Map.new(state.children, fn {key, child} ->
            if child[:monitor_ref] == ref and child.status == :running do
              {key, Restore.reconcile_stopped_child(child, reason)}
            else
              {key, child}
            end
          end)

        {:noreply, %{state | children: children}}

      {launch, state} ->
        {:noreply, fail_launch(launch, reason, state)}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp complete_matching(children, sid, payload, child_event_id) do
    Enum.map_reduce(children, nil, fn {key, child}, _ ->
      if child.session_id == sid and child.status == :running and
           not superseded?(sid, child_event_id) do
        {:ok, context} =
          DelegationEvents.completed(
            child.context,
            %{
              child: %{session_id: sid},
              child_event_id: child_event_id,
              result: Restore.bounded(payload)
            }
          )

        Events.unsubscribe_session(sid)
        {{key, %{child | context: context, status: :completed}}, :ok}
      else
        {{key, child}, nil}
      end
    end)
    |> then(fn {pairs, result} -> {Map.new(pairs), result} end)
  end

  # A completion can still be queued here when the child is continued. The later
  # message in the child's log shows that it belongs to an earlier turn. Every
  # session's calls wait behind this, so it loads only the types it compares.
  defp superseded?(sid, event_id) do
    sid
    |> Events.list_session(types: ["turn.completed", "message.user"])
    |> Enum.drop_while(&(&1.event_id != event_id))
    |> Enum.any?(&(&1.type == "message.user"))
  end

  defp progress_matching(children, sid, event) do
    Map.new(children, fn {key, child} ->
      if child.session_id == sid and child.status == :running do
        {:ok, context} =
          DelegationEvents.progressed(
            child.context,
            %{
              child: %{session_id: sid},
              child_event: event.type,
              child_event_id: event.event_id,
              turn: event.payload["turn"]
            }
          )

        {key, %{child | context: context}}
      else
        {key, child}
      end
    end)
  end

  defp runner(id, opts) do
    case Keyword.get(opts, :runner_lookup, &Catalog.fetch/1).(id) do
      {:ok, module} -> {:ok, module}
      :error -> {:error, :unknown_harness}
      {:error, _reason} = error -> error
    end
  end

  defp pending_ask_first(nil), do: {:error, :not_found}

  defp pending_ask_first(%{status: :selected, selection: %{"outcome" => "ask_first"}} = node),
    do: {:ok, node}

  defp pending_ask_first(%{status: :awaiting_acknowledgement}),
    do: {:error, :operator_acknowledgement_required}

  defp pending_ask_first(%{decision: decision}) when not is_nil(decision),
    do: {:error, :already_decided}

  defp pending_ask_first(_node), do: {:error, :not_pending}

  defp pending_acknowledgement(nil, _event_id), do: {:error, :not_found}

  defp pending_acknowledgement(
         %{status: :awaiting_acknowledgement, acknowledgement: %{event_id: event_id} = request},
         event_id
       ),
       do: {:ok, request}

  defp pending_acknowledgement(%{status: :awaiting_acknowledgement}, _stale_event_id),
    do: {:error, :stale_acknowledgement}

  defp pending_acknowledgement(%{acknowledgement: request}, _event_id) when not is_nil(request),
    do: {:error, :already_decided}

  defp pending_acknowledgement(_node, _event_id), do: {:error, :not_pending}

  defp acknowledgement_decision(decision, request, operator) do
    %{
      kind: "permission_acknowledgement",
      outcome: if(decision == :approve, do: :approved, else: :rejected),
      actor: operator,
      acknowledgement_event_id: request.event_id,
      acknowledgement: request.context,
      selection: request.selection
    }
  end

  defp decision_selection(:reject, nil, _node), do: {:ok, nil}

  defp decision_selection(
         :approve,
         %{harness_id: harness_id, model_id: model_id} = selection,
         node
       )
       when is_binary(harness_id) do
    eligible? =
      Enum.any?(node.candidates, fn candidate ->
        candidate["harness_id"] == harness_id and candidate["model_id"] == model_id and
          candidate["permission_mode_id"] == Map.get(selection, :permission_mode_id) and
          candidate["eligible?"] in [true, "true"] and candidate["exclusion_reasons"] == []
      end)

    if eligible?, do: {:ok, selection}, else: {:error, :ineligible_selection}
  end

  defp decision_selection(:approve, _selection, _node), do: {:error, :invalid_selection}
  defp decision_selection(:reject, _selection, _node), do: {:error, :invalid_selection}
  defp decision_selection(_decision, _selection, _node), do: {:error, :invalid_decision}

  defp decision_payload(:approve, selection),
    do: %{outcome: :approved, selection: selection, actor: "operator"}

  defp decision_payload(:reject, nil), do: %{outcome: :rejected, actor: "operator"}

  # Shared by :launch and :decide-approve. Fast duplicate checks run in the
  # caller's process; the actual session start (runner resolution + probes +
  # Agent.start_session) runs in a supervised task and completes via
  # GenServer.reply from handle_info.
  defp begin_launch(state, context, %{harness_id: _harness_id} = selection, opts, from) do
    key = {context.session_id, context.delegation_id}

    case Map.fetch(state.children, key) do
      {:ok, child} ->
        GenServer.reply(from, {:ok, public(child)})
        {:noreply, state}

      :error ->
        node = delegation_node(context.session_id, context.delegation_id)

        cond do
          Map.has_key?(state.launches, key) ->
            {:reply, {:error, :launch_in_progress}, state}

          # Settled (for example cancelled) between routing and this launch.
          node && node.status in @settled ->
            {:reply, {:error, :delegation_already_settled}, state}

          true ->
            reservation =
              Budget.find_reservation(state.budgets, context) || recorded_reservation(context)

            opts = Keyword.put(opts, :reservation, reservation)
            harness_id = selection.harness_id

            task =
              Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
                run_launch(harness_id, context, selection, opts)
              end)

            # Keyed by the delegation key (not the task ref): the point is to
            # recognize an in-flight launch of the same delegation.
            launch = %{
              from: from,
              ref: task.ref,
              context: context,
              selection: selection,
              opts: opts,
              cancel_from: [],
              cancel_opts: []
            }

            {:noreply, %{state | launches: Map.put(state.launches, key, launch)}}
        end
    end
  end

  defp run_launch(harness_id, context, selection, opts) do
    with {:ok, runner} <- runner(harness_id, opts),
         child_opts = child_opts(context, selection, runner, opts),
         :ok <- confirm_acknowledgement(child_opts) do
      case Agent.start_session(prompt(context), child_opts) do
        {:error, {refusal, %{} = acknowledgement}}
        when refusal in [
               :permission_acknowledgement_required,
               :permission_acknowledgement_invalid
             ] ->
          {:acknowledgement_required, acknowledgement,
           permission_mode_details(child_opts, acknowledgement)}

        result ->
          result
      end
    end
  end

  # Admission ignores an acknowledgement when the mode no longer needs one, so
  # a context that changed that way would start unseen. This only adds a
  # refusal; admission still makes its own comparison.
  defp confirm_acknowledgement(child_opts) do
    with approved when not is_nil(approved) <- child_opts[:permission_acknowledgement],
         {:ok, current, mode} <- preview_permission(child_opts) do
      if current == approved, do: :ok, else: {:acknowledgement_required, current, mode}
    else
      nil -> :ok
      {:error, _reason} = error -> error
    end
  end

  # What the mode allows, for the operator. Shown only when a fresh preview
  # reproduces the exact context being acknowledged; otherwise nil, never a
  # description that might belong to something else.
  defp permission_mode_details(child_opts, acknowledgement) do
    case preview_permission(child_opts) do
      {:ok, ^acknowledgement, mode} -> mode
      _changed_or_unavailable -> nil
    end
  end

  defp preview_permission(child_opts) do
    with {:ok, workspace} <-
           Workspaces.preview_new(child_opts[:session_id], child_opts[:project]),
         {:ok, policy} <-
           Selections.preview(
             child_opts[:runner],
             Keyword.take(child_opts, [:model_id, :permission_mode_id]),
             directory: workspace.path,
             workspace: workspace
           ) do
      mode =
        policy.permission_mode &&
          Map.take(policy.permission_mode.effective, [
            :label,
            :description,
            :filesystem,
            :commands,
            :network
          ])

      {:ok, SelectionPolicy.permission_acknowledgement(policy, workspace), mode}
    end
  end

  defp pop_launch(state, ref) do
    case Enum.find(state.launches, fn {_key, launch} -> launch.ref == ref end) do
      nil -> nil
      {key, launch} -> {launch, %{state | launches: Map.delete(state.launches, key)}}
    end
  end

  # The launch entry has already been popped by pop_launch/2; this only
  # records the failure on the spine and replies to the parked caller.
  defp fail_launch(launch, reason, state) do
    {:ok, _} =
      DelegationEvents.failed(launch.context, %{
        reason: inspect(reason),
        retry: "explicit_new_delegation_required"
      })

    GenServer.reply(launch.from, {:error, reason})

    Enum.each(
      launch.cancel_from,
      &GenServer.reply(
        &1,
        {:ok, %{session_id: nil, status: :failed, selection: launch.selection}}
      )
    )

    state
  end

  # Only a confirmed stop is recorded as a cancellation. A child that is already
  # gone settles from its own log; an unconfirmed one stays :running here, and
  # its monitor settles it when it does stop, naming the same requester.
  defp cancel_child(%{status: :running} = child, opts) do
    case Agent.cancel(child.session_id) do
      :ok ->
        {status, context} = record_stop(child.context, child.session_id, opts)
        Events.unsubscribe_session(child.session_id)
        child = %{child | context: context, status: status}
        {{:ok, public(child)}, child}

      {:error, :not_found} ->
        child = Restore.reconcile_stopped_child(child, :child_session_not_running)
        {{:ok, public(child)}, child}

      {:error, reason} ->
        {{:error, {:cancel_unconfirmed, reason}},
         Map.put_new(child, :cancel_opts, requester(opts))}
    end
  end

  defp cancel_child(child, _opts), do: {{:ok, public(child)}, child}

  # A child can finish or fail before its cancel takes effect. Its log then ends
  # with that outcome, and that is what gets recorded.
  defp record_stop(context, child_id, opts) do
    case Restore.latest_child_outcome(Events.list_session(child_id), :stopped) do
      {status, event} when status in [:completed, :failed] ->
        {:ok, context} = Restore.terminal_event(context, child_id, status, event)
        {status, context}

      _cancelled_or_unfinished ->
        attrs = %{reason: cancel_reason(opts), child: %{session_id: child_id}}
        {:ok, context} = DelegationEvents.cancelled(context, attrs, requester(opts))
        {:cancelled, context}
    end
  end

  defp requester(opts), do: Keyword.take(opts, [:provenance])

  defp cancel_reason(opts) do
    case opts[:provenance] do
      %{"initiated_by" => %{"type" => "agent"}} -> "agent_cancelled"
      _operator -> "operator_cancelled"
    end
  end

  # No live handle: the event log says whether there is anything to stop.
  defp cancel_unattached(parent, id, opts, state) do
    node = delegation_node(parent, id)

    cond do
      is_nil(node) ->
        {:reply, {:error, :not_found}, state}

      node.status in @settled ->
        {:reply, {:ok, unattached(node, node.status)}, state}

      node.status == :running ->
        {children, _restored} = Restore.children(parent, state.children)
        {reply, child} = cancel_child(Map.fetch!(children, {parent, id}), opts)
        {:reply, reply, %{state | children: Map.put(children, {parent, id}, child)}}

      true ->
        {:reply, cancel_before_launch(parent, id, node, opts), state}
    end
  end

  # A launch interrupted by a Lifecycle restart can leave a started child that
  # no delegation event names yet; its session id is deterministic.
  defp cancel_before_launch(parent, id, node, opts) do
    child_id = child_session_id(id)
    context = Restore.context(parent, id, node)

    case Agent.cancel(child_id) do
      {:error, reason} when reason != :not_found ->
        {:error, {:cancel_unconfirmed, reason}}

      _stopped ->
        # A refused start can leave workspace events, but never this one.
        if Enum.any?(Events.list_session(child_id), &(&1.type == "session.started")) do
          {status, _context} = record_stop(context, child_id, opts)
          {:ok, %{unattached(node, status) | session_id: child_id}}
        else
          {:ok, _context} =
            DelegationEvents.cancelled(
              context,
              %{reason: "cancelled_before_launch"},
              requester(opts)
            )

          {:ok, unattached(node, :cancelled)}
        end
    end
  end

  defp unattached(node, status),
    do: %{session_id: (node.child || %{})["session_id"], status: status, selection: nil}

  defp delegation_node(parent, id),
    do: DelegationEvents.fold(Events.list_session(parent)).delegations[id]

  defp parent_workspace(parent) do
    case parent |> Events.list_session() |> Workspaces.fold() do
      {:ok, workspace} -> workspace
      {:error, _reason} -> nil
    end
  end

  defp operator_provenance(operator \\ "operator"),
    do: Events.provenance(:user, operator, initiated_by: Events.actor(:user, operator))

  @prompt_sections [
    {"Objective", "objective"},
    {"Context", "context"},
    {"Constraints", "constraints"},
    {"Expected output", "expected_output"}
  ]

  # The child sees nothing of the parent's conversation, so it gets every field
  # the operator approved, rebuilt from the durable request.
  defp prompt(context) do
    requested =
      case delegation_node(context.session_id, context.delegation_id) do
        %{requested: %{} = requested} -> requested
        _missing -> %{}
      end

    sections =
      for {title, key} <- @prompt_sections,
          text = requested[key],
          is_binary(text) and String.trim(text) != "",
          do: "## #{title}\n\n#{text}"

    if sections == [], do: "delegated work", else: Enum.join(sections, "\n\n")
  end

  defp child_session_id(delegation_id), do: "delegation-" <> delegation_id

  defp child_opts(context, selection, runner, opts) do
    workspace = Keyword.get(opts, :workspace)
    project = if workspace && workspace.kind == :project, do: workspace.project_id

    reservation = reservation_for(context, opts)

    [
      session_id: child_session_id(context.delegation_id),
      runner: runner,
      model_id: selection.model_id,
      permission_mode_id: Map.get(selection, :permission_mode_id),
      project: project,
      delegation_limits:
        Budget.child_limits(reservation && reservation.limits, context.delegation_id),
      parent_delegation_id: context.delegation_id
    ] ++
      Budget.inherited_opts(reservation, opts) ++
      Keyword.take(opts, [:test_pid, :stream, :timeout, :permission_acknowledgement])
  end

  defp launch_payload(context, child_id, selection, parent_workspace, reservation) do
    %{
      child:
        %{
          session_id: child_id,
          harness_id: selection.harness_id,
          model_id: selection.model_id
        }
        |> maybe_put(:permission_mode_id, Map.get(selection, :permission_mode_id))
    }
    |> maybe_put(:persona, inherited_persona(reservation))
    |> maybe_put_workspace_lineage(context, child_id, parent_workspace)
  end

  defp inherited_persona(%{inherited_opts: inherited_opts}),
    do: Keyword.get(inherited_opts, :persona_snapshot)

  defp inherited_persona(_reservation), do: nil

  # A pending ask-first delegation may outlive the Lifecycle process. Rebuild
  # the immutable reservation from its durable request so launch never falls
  # back to mutable persona state (or loses the persona entirely).
  defp recorded_reservation(context) do
    node =
      context.session_id
      |> Events.list_session()
      |> DelegationEvents.fold()
      |> get_in([:delegations, context.delegation_id])

    with %{limits: limits} = node <- node,
         {:ok, limits} <- Budget.normalize_limits(context.session_id, limits) do
      inherited_opts =
        case node.persona do
          persona when is_map(persona) -> [persona_snapshot: persona]
          _other -> []
        end

      %{
        parent_session_id: context.session_id,
        limits: limits,
        inherited_opts: Budget.immutable_inherited_opts(inherited_opts),
        durable?: true,
        committed_at: nil
      }
    else
      _other -> nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_workspace_lineage(payload, context, child_id, %Workspace{} = parent_workspace) do
    child_workspace =
      child_id
      |> Events.list_session()
      |> Workspaces.fold()

    case child_workspace do
      {:ok, %Workspace{} = child_workspace} ->
        Map.put(payload, :workspace_lineage, %{
          schema_version: 1,
          delegation_id: context.delegation_id,
          relationship: workspace_relationship(parent_workspace, child_workspace),
          parent: public_workspace(parent_workspace),
          child: public_workspace(child_workspace)
        })

      {:error, _reason} ->
        payload
    end
  end

  defp maybe_put_workspace_lineage(payload, _context, _child_id, _parent_workspace), do: payload

  defp workspace_relationship(%Workspace{kind: :project}, %Workspace{kind: :project}),
    do: :same_project

  defp workspace_relationship(%Workspace{kind: :temporary}, %Workspace{kind: :temporary}),
    do: :isolated_child

  defp workspace_relationship(_parent, _child), do: :resolved_child

  defp public_workspace(%Workspace{} = workspace) do
    %{
      session_id: workspace.session_id,
      kind: workspace.kind,
      path: workspace.path,
      project_id: workspace.project_id
    }
  end

  defp reservation_for(_context, opts), do: Keyword.get(opts, :reservation)

  # A running child is still subscribed. A completed one was unsubscribed when
  # it settled, whether or not its process is still monitored.
  defp attach_for_continuation(%{status: :running} = child), do: {:ok, child}

  defp attach_for_continuation(%{monitor_ref: ref} = child) when is_reference(ref),
    do: reattach(child)

  defp attach_for_continuation(child) do
    node = delegation_node(child.context.session_id, child.context.delegation_id)
    child_events = Events.list_session(child.session_id)

    with %{status: :completed} <- node,
         {:ok, workspace} <- Workspaces.preview_restoration(child.session_id, child_events),
         :ok <- Restore.validate_workspace_lineage(node, workspace) do
      reattach(child)
    else
      nil -> {:error, :delegation_event_missing}
      %{status: _status} -> {:error, :not_running}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reattach(child) do
    case Session.whereis(child.session_id) do
      nil ->
        {:error, :not_running}

      pid ->
        if child.monitor_ref, do: Process.demonitor(child.monitor_ref, [:flush])
        Events.subscribe_session(child.session_id)
        {:ok, %{child | monitor_ref: Process.monitor(pid)}}
    end
  end

  defp send_continuation(previous, attached, message) do
    case Agent.send_message(attached.session_id, message) do
      :ok ->
        {:ok, context} =
          DelegationEvents.continued(attached.context, %{
            child: %{session_id: attached.session_id},
            action: "message_sent"
          })

        child = %{attached | context: context, status: :running}
        {{:ok, public(child)}, child}

      {:error, reason} ->
        if previous.status == :completed, do: Events.unsubscribe_session(attached.session_id)
        {{:error, reason}, attached}
    end
  end

  # The caller has subscribed. Monitoring before reading the log means a child
  # that stops after the read is reported by :DOWN instead of being missed.
  defp attach_child(session_id, context, selection) do
    pid = Session.whereis(session_id)

    child = %{
      session_id: session_id,
      context: context,
      status: :running,
      selection: selection,
      monitor_ref: pid && Process.monitor(pid)
    }

    liveness = if pid, do: :alive, else: :stopped

    case Restore.latest_child_outcome(Events.list_session(session_id), liveness) do
      nil when is_nil(pid) ->
        Restore.reconcile_stopped_child(child, :child_session_not_running)

      nil ->
        child

      {status, event} ->
        {:ok, context} = Restore.terminal_event(context, session_id, status, event)
        Events.unsubscribe_session(session_id)
        %{child | context: context, status: status}
    end
  end

  defp public(child),
    do: %{session_id: child.session_id, status: child.status, selection: child.selection}
end
