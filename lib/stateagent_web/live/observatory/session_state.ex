defmodule StateagentWeb.Observatory.SessionState do
  @moduledoc """
  Incremental fold state for the Observatory session page.

  The semantic views of the session page are folds over the event log. This
  module folds them *incrementally*: `init/2` folds the loaded history once
  at mount, and `event/2` folds each broadcast event into the existing
  state — no re-reading or re-folding of the log per broadcast (which was
  quadratic over a session's life).

  Every view stays the same fold the full-log version computes:

    * transcript — `Stateagent.Events.Transcript`'s accumulator, mirrored
      to the LiveView stream as `{insert, update}` changes
    * summary/counters/state — `Stateagent.Events.Sessions.apply_event/2`
      (the same fold materialized per session on the spine)
    * stats — turn/round/per-turn/duration counters, with tool calls
      derived from the transcript items (`Sessions.stats/1`'s shape)
    * delegation/workspace/selection/runner/round-pause — per-event
      applications of the same folds (`DelegationEvents.apply_event/2`,
      `Workspaces.apply_event/2`, first-durable-selection semantics)

  A detected id gap (batched token rows persisting between broadcasts)
  is the caller's concern: it fetches the missed id range and folds it
  through `apply_events/2` like any other events.
  """

  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions
  alias Stateagent.Events.Transcript
  alias Stateagent.Projects
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Workspaces

  defstruct [
    :session_id,
    :max_id,
    :has_events?,
    :transcript_acc,
    :transcript_items,
    :summary,
    :stats,
    :stats_acc,
    :delegation,
    :workspace_view,
    :selection,
    :selection_determined?,
    :persona_view,
    :persona_determined?,
    :active_runner,
    :runner_determined?,
    :round_pause
  ]

  @legacy_runner %{"type" => "unknown", "id" => "legacy"}

  @type t :: %__MODULE__{
          session_id: String.t(),
          max_id: pos_integer() | nil,
          has_events?: boolean(),
          transcript_acc: Transcript.acc(),
          transcript_items: [Transcript.item()],
          summary: Sessions.summary() | nil,
          stats: map(),
          stats_acc: map(),
          delegation: map(),
          workspace_view: map(),
          selection: map() | nil,
          selection_determined?: boolean(),
          persona_view: map() | nil,
          persona_determined?: boolean(),
          active_runner: map(),
          runner_determined?: boolean(),
          round_pause: map() | nil
        }

  @doc "Folds the loaded history into the initial view state."
  @spec init(String.t(), [Event.t()]) :: t()
  def init(session_id, events) do
    state = Enum.reduce(events, new(session_id), fn event, state -> drop_event(state, event) end)
    %{state | has_events?: events != []}
  end

  @doc "The chronological transcript items."
  @spec transcript_items(t()) :: [Transcript.item()]
  def transcript_items(%{transcript_items: items}), do: items

  @doc """
  Folds one broadcast event, returning the updated state and the
  transcript changes (chronological inserts/updates) to mirror into the
  LiveView stream.
  """
  @spec event(t(), Event.t()) :: {t(), [Transcript.change()]}
  def event(%__MODULE__{} = state, %Event{} = event) do
    {transcript_acc, changes} = Transcript.apply_event(state.transcript_acc, event)
    items = apply_changes(state.transcript_items, changes)
    summary = Sessions.apply_event(state.summary, event)
    stats_acc = advance_stats_acc(state.stats_acc, event)

    state =
      %{
        state
        | transcript_acc: transcript_acc,
          transcript_items: items,
          summary: summary,
          stats_acc: stats_acc,
          stats: finalize_stats(stats_acc, summary, items),
          max_id: max_id(state.max_id, event.id),
          has_events?: true
      }
      |> advance_delegation(event)
      |> advance_workspace(event)
      |> advance_selection(event)
      |> advance_persona(event)
      |> advance_active_runner(event)
      |> advance_round_pause(event)

    {state, changes}
  end

  @doc "Folds an ordered list of events, accumulating the transcript changes."
  @spec apply_events(t(), [Event.t()]) :: {t(), [Transcript.change()]}
  def apply_events(state, events) do
    Enum.reduce(events, {state, []}, fn event, {state, changes} ->
      {state, event_changes} = event(state, event)
      {state, changes ++ event_changes}
    end)
  end

  @doc "The summary-derived session state (`Sessions.state/1`'s fold form)."
  @spec state(t()) :: Sessions.state()
  def state(%{summary: summary}) do
    if summary, do: summary.state, else: :running
  end

  @doc """
  The selection view: the first durable selection event (a
  `selection.resolved`, or a legacy `session.started` carrying selections)
  determines it; later events never change it.
  """
  @spec selection_view(t()) :: map() | nil
  def selection_view(%{selection: selection}), do: selection

  @doc """
  The session-start persona + orchestration pattern view: the first
  `session.started` event determines it (resumed starts re-record the
  original resolution), later events never change it.
  """
  @spec persona_view(t()) :: map() | nil
  def persona_view(%{persona_view: persona_view}), do: persona_view

  # -- internals -----------------------------------------------------------

  defp new(session_id) do
    %__MODULE__{
      session_id: session_id,
      max_id: nil,
      has_events?: false,
      transcript_acc: Transcript.init(),
      transcript_items: [],
      summary: nil,
      stats: empty_stats(),
      stats_acc: %{
        turn_starts: 0,
        rounds: 0,
        per_turn: %{},
        current_turn: 1,
        first_at: nil,
        last_event_at: nil
      },
      delegation: DelegationEvents.finish(%{delegations: %{}, roots: []}),
      workspace_view: %{workspace: nil, project: nil, failure: nil, restored?: false},
      selection: nil,
      selection_determined?: false,
      persona_view: nil,
      persona_determined?: false,
      active_runner: @legacy_runner,
      runner_determined?: false,
      round_pause: nil
    }
  end

  defp drop_event(state, event), do: event(state, event) |> elem(0)

  defp apply_changes(items, changes) do
    Enum.reduce(changes, items, fn
      {:insert, index, item}, items -> List.insert_at(items, index, item)
      {:update, index, item}, items -> List.replace_at(items, index, item)
    end)
  end

  defp max_id(nil, id), do: id
  defp max_id(max_id, nil), do: max_id
  defp max_id(max_id, id), do: max(max_id, id)

  defp empty_stats do
    %{
      input_tokens: 0,
      output_tokens: 0,
      event_count: 0,
      turns: 0,
      rounds: 0,
      per_turn: [],
      tool_calls: [],
      duration_ms: nil
    }
  end

  # Same shape as `Sessions.stats/1`, maintained incrementally: token sums
  # and event count come from the summary fold, turn/round/per-turn/duration
  # from the stats accumulator, tool calls from the transcript items.
  defp finalize_stats(acc, summary, items) do
    per_turn = acc.per_turn |> Map.values() |> Enum.sort_by(& &1.turn)

    %{
      input_tokens: summary.input_tokens,
      output_tokens: summary.output_tokens,
      event_count: summary.event_count,
      turns: if(acc.turn_starts > 0, do: acc.turn_starts, else: min(acc.rounds, 1)),
      rounds: acc.rounds,
      per_turn: per_turn,
      tool_calls: tool_calls(items),
      duration_ms: duration_ms(acc)
    }
  end

  defp advance_stats_acc(acc, %Event{type: "turn.started", payload: payload, at: at}) do
    %{
      acc
      | turn_starts: acc.turn_starts + 1,
        current_turn: payload["turn"] || acc.current_turn,
        first_at: acc.first_at || at,
        last_event_at: at
    }
  end

  defp advance_stats_acc(acc, %Event{type: "llm.response", payload: payload, at: at}) do
    {input, output} = summary_usage(payload)

    per_turn =
      Map.update(
        acc.per_turn,
        acc.current_turn,
        %{turn: acc.current_turn, input_tokens: input, output_tokens: output, rounds: 1},
        fn turn ->
          %{
            turn
            | input_tokens: turn.input_tokens + input,
              output_tokens: turn.output_tokens + output,
              rounds: turn.rounds + 1
          }
        end
      )

    %{
      acc
      | rounds: acc.rounds + 1,
        per_turn: per_turn,
        first_at: acc.first_at || at,
        last_event_at: at
    }
  end

  defp advance_stats_acc(acc, %Event{at: at}),
    do: %{acc | first_at: acc.first_at || at, last_event_at: at}

  defp summary_usage(payload) do
    usage = get_in(payload, ["raw", "usage"]) || %{}
    {usage["prompt_tokens"] || 0, usage["completion_tokens"] || 0}
  end

  defp duration_ms(%{first_at: nil}), do: nil

  defp duration_ms(acc) do
    last = acc[:last_event_at] || acc.first_at
    DateTime.diff(last, acc.first_at, :millisecond)
  end

  defp tool_calls(items) do
    items
    |> Enum.filter(&(&1.kind == :tool))
    |> Enum.map(fn item ->
      %{
        name: item.name,
        tool_use_id: item.tool_use_id,
        latency_ms: item.result && DateTime.diff(item.result.at, item.at, :microsecond) / 1000,
        is_error: (item.result && item.result.is_error) || false
      }
    end)
  end

  defp advance_delegation(state, %Event{type: "delegation." <> _rest} = event) do
    delegation = DelegationEvents.apply_event(state.delegation, event)
    %{state | delegation: DelegationEvents.finish(delegation)}
  end

  defp advance_delegation(state, %Event{}), do: state

  defp advance_workspace(state, %Event{type: "workspace.resolved"} = event) do
    view = state.workspace_view
    workspace = Workspaces.apply_event(event, view.workspace)

    %{
      state
      | workspace_view: %{
          view
          | workspace: workspace,
            project: project_for_workspace(workspace, view)
        }
    }
  end

  defp advance_workspace(state, %Event{type: "workspace.failed"} = event) do
    %{state | workspace_view: %{state.workspace_view | failure: event}}
  end

  defp advance_workspace(state, %Event{type: "session.started", payload: %{"resumed" => true}}) do
    %{state | workspace_view: %{state.workspace_view | restored?: true}}
  end

  defp advance_workspace(state, %Event{}), do: state

  defp project_for_workspace(nil, _view), do: nil
  defp project_for_workspace(%{project_id: nil}, _view), do: nil

  defp project_for_workspace(%{project_id: project_id}, %{
         workspace: %{project_id: project_id},
         project: project
       }),
       do: project

  defp project_for_workspace(%{project_id: project_id}, _view),
    do: Projects.get_project(project_id)

  defp advance_selection(%{selection_determined?: true} = state, %Event{}), do: state

  defp advance_selection(state, %Event{type: "selection.resolved"} = event) do
    %{state | selection: selection_view_from_event(event), selection_determined?: true}
  end

  defp advance_selection(
         state,
         %Event{type: "session.started", payload: %{"selections" => _}} = event
       ) do
    %{state | selection: selection_view_from_event(event), selection_determined?: true}
  end

  defp advance_selection(state, %Event{}), do: state

  # The persona + pattern knobs are resolved once at session
  # start; the payload carries the full-text persona snapshot verbatim, so
  # the display is replay-exact even after the persona row is edited/deleted.
  defp advance_persona(%{persona_determined?: true} = state, %Event{}), do: state

  defp advance_persona(state, %Event{type: "session.started", payload: payload}) do
    %{
      state
      | persona_view: %{
          persona: payload["persona"],
          orchestration_pattern: payload["orchestration_pattern"]
        },
        persona_determined?: true
    }
  end

  defp advance_persona(state, %Event{}), do: state

  defp selection_view_from_event(event) do
    case SelectionPolicy.load_session([event]) do
      {:ok, stored} ->
        %{
          state: :resolved,
          runner_id: stored.runner_id,
          requested_id: stored.requested.model_id,
          effective_id: stored.model && stored.model.id,
          source: stored.model && stored.model.source,
          permission_requested_id: stored.requested.permission_mode_id,
          permission_effective_id: stored.permission_mode && stored.permission_mode.id,
          permission_source: stored.permission_mode && stored.permission_mode.source
        }

      :legacy ->
        nil

      {:error, _reason} ->
        %{state: :invalid}
    end
  end

  defp advance_active_runner(%{runner_determined?: true} = state, %Event{}), do: state

  defp advance_active_runner(state, %Event{} = event) do
    provenance = Event.normalized_provenance(event)
    runner = provenance["runner"]
    actor = get_in(provenance, ["actor"])

    cond do
      is_map(runner) ->
        %{state | active_runner: runner, runner_determined?: true}

      is_map(actor) and actor["type"] in ["runner", "agent"] ->
        %{state | active_runner: actor, runner_determined?: true}

      true ->
        state
    end
  end

  defp advance_round_pause(state, %Event{type: "turn.paused", payload: payload}),
    do: %{state | round_pause: payload}

  defp advance_round_pause(state, %Event{}), do: state
end
