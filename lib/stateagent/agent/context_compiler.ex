defmodule Stateagent.Agent.ContextCompiler do
  @moduledoc """
  Integrates session events into a typed context projection: at the end of
  every turn (`integrate/4`, trigger `turn_end`) and, for long turns, at a
  round boundary inside the turn (`integrate_mid_turn/5`).

  Every lifecycle transition and the exact provider exchange are appended to
  `Stateagent.Events`. Only a validated `context.integration.completed` event
  advances the durable projection.
  """

  alias Stateagent.Agent.ContextProjection
  alias Stateagent.Events
  alias Stateagent.LLM.ChatCompletions

  @compiler_version 3

  # `llm.request` is excluded because its payload repeats the previous wire
  # input; `message.user`, `llm.response` and `tool.result` carry the turn's
  # new content, so integrator input grows with the turn, not the session.
  @excluded_source_types ~w(llm.request llm.token context.integration.started context.integration.request context.integration.response context.integration.completed context.integration.failed context.integration.judge)

  # Why an integration ran. Every context.integration.* payload carries one:
  # "turn_end" folds a completed turn; the others run at a round boundary
  # inside a turn ("threshold" = request-size backstop; "judge" =
  # seam judge; "checkpoint" = the agent's checkpoint tool).
  @triggers ~w(turn_end threshold judge checkpoint)
  @mid_turn_triggers @triggers -- ["turn_end"]

  def triggers, do: @triggers

  @doc """
  Folds completed turn `turn` into `previous` (trigger `turn_end`).
  """
  def integrate(session_id, %ContextProjection{} = previous, turn, opts) do
    run(session_id, previous, %{turn: turn, trigger: "turn_end"}, opts)
  end

  @doc """
  Integrates the events up to `boundary.event_id` (the last event of a round,
  normally its final `tool.result`) while turn `turn` is still running. The
  resulting projection's cursor is that event, so the turn-end integration
  later reads only what happened after it.

  `boundary` is `%{event_id:, trigger:, round:}` plus an optional `:detail`
  map recorded on `context.integration.started` as `"trigger_detail"`.
  `trigger` is one of the mid-turn triggers (`threshold`, `judge`,
  `checkpoint`); `round` is the round about to run.
  """
  def integrate_mid_turn(
        session_id,
        %ContextProjection{} = previous,
        turn,
        %{event_id: event_id, trigger: trigger, round: round} = boundary,
        opts
      )
      when trigger in @mid_turn_triggers and is_binary(event_id) do
    run(
      session_id,
      previous,
      %{
        turn: turn,
        trigger: trigger,
        round: round,
        event_id: event_id,
        detail: Map.get(boundary, :detail)
      },
      opts
    )
  end

  defp run(session_id, previous, boundary, opts) do
    do_integrate(session_id, previous, boundary, opts)
  rescue
    exception -> unexpected_failure(session_id, boundary, {:exception, exception})
  catch
    kind, reason -> unexpected_failure(session_id, boundary, {kind, reason})
  end

  defp do_integrate(session_id, previous, boundary, opts) do
    events = Events.list_session(session_id)

    case boundary_event(events, boundary) do
      {:ok, boundary_event} ->
        integrate_completed_turn(session_id, previous, boundary_event, boundary, events, opts)

      {:error, reason} ->
        last_event = List.last(events)

        fail(
          session_id,
          boundary,
          :source_events,
          reason,
          last_event && last_event.event_id,
          last_event && last_event.correlation_id
        )
    end
  end

  defp unexpected_failure(session_id, boundary, reason) do
    last_event = session_id |> Events.list_session() |> List.last()

    fail(
      session_id,
      boundary,
      :unexpected,
      reason,
      last_event && last_event.event_id,
      last_event && last_event.correlation_id
    )
  end

  defp integrate_completed_turn(session_id, previous, completed_turn, boundary, events, opts) do
    turn = boundary.turn
    source_events = source_events(events, previous.source_event_cursor, completed_turn.id)
    source_event_ids = Enum.map(source_events, & &1.event_id)
    correlation_id = completed_turn.correlation_id

    {:ok, started} =
      Events.emit(
        session_id,
        "context.integration.started",
        %{
          "compiler_version" => @compiler_version,
          "turn" => turn,
          "previous_projection_version" => previous.version,
          "previous_source_event_cursor" => previous.source_event_cursor,
          "source_event_ids" => source_event_ids
        }
        |> put_trigger(boundary)
        |> put_trigger_detail(boundary),
        event_opts(completed_turn.event_id, correlation_id)
      )

    request_body = request_body(previous, source_events, opts)

    {:ok, request_event} =
      Events.emit(
        session_id,
        "context.integration.request",
        %{
          "compiler_version" => @compiler_version,
          "turn" => turn,
          "source_event_ids" => source_event_ids,
          "raw" => request_body
        }
        |> put_trigger(boundary),
        event_opts(started.event_id, correlation_id)
      )

    case call_integrator(request_body, opts) do
      {:ok, response} ->
        handle_response(
          session_id,
          response,
          previous,
          {completed_turn, boundary},
          events,
          source_event_ids,
          request_event,
          correlation_id
        )

      {:error, reason} ->
        fail(session_id, boundary, :request, reason, request_event.event_id, correlation_id)
    end
  end

  def restore(events) do
    allowed_source_ids = events |> Enum.map(& &1.event_id) |> Enum.reject(&is_nil/1)

    events
    |> Enum.reverse()
    |> Enum.reduce_while(ContextProjection.empty(), fn
      %{type: "context.integration.completed", payload: %{"projection" => payload}}, _acc ->
        case ContextProjection.restore(payload, allowed_source_ids) do
          {:ok, projection} -> {:halt, projection}
          {:error, _reason} -> {:cont, ContextProjection.empty()}
        end

      _event, acc ->
        {:cont, acc}
    end)
  end

  defp handle_response(
         session_id,
         response,
         previous,
         {completed_turn, boundary},
         events,
         source_event_ids,
         request_event,
         correlation_id
       ) do
    turn = boundary.turn

    {:ok, response_event} =
      Events.emit(
        session_id,
        "context.integration.response",
        %{
          "compiler_version" => @compiler_version,
          "turn" => turn,
          "source_event_ids" => source_event_ids,
          "raw" => response
        }
        |> put_trigger(boundary),
        event_opts(request_event.event_id, correlation_id, :agent, "context_integrator")
      )

    allowed_source_ids = events |> Enum.map(& &1.event_id) |> Enum.reject(&is_nil/1)

    with {:ok, raw_attrs} <- decode_projection(response),
         {attrs, truncations} = ContextProjection.cap(raw_attrs),
         {:ok, projection} <-
           ContextProjection.build(
             attrs,
             previous.version + 1,
             completed_turn.event_id,
             allowed_source_ids
           ),
         {:ok, completed} <-
           Events.emit(
             session_id,
             "context.integration.completed",
             %{
               "compiler_version" => @compiler_version,
               "turn" => turn,
               "source_event_ids" => source_event_ids,
               "projection" => ContextProjection.to_map(projection),
               "truncations" => truncations
             }
             |> put_trigger(boundary),
             event_opts(response_event.event_id, correlation_id)
           ) do
      {:ok, projection, completed.event_id}
    else
      {:error, reason} ->
        fail(session_id, boundary, :validation, reason, response_event.event_id, correlation_id)
    end
  end

  defp fail(session_id, boundary, stage, reason, causation_id, correlation_id) do
    Events.emit(
      session_id,
      "context.integration.failed",
      %{
        "compiler_version" => @compiler_version,
        "turn" => boundary.turn,
        "stage" => to_string(stage),
        "reason" => inspect(reason)
      }
      |> put_trigger(boundary),
      event_opts(causation_id, correlation_id)
    )

    {:error, reason}
  end

  defp put_trigger(payload, %{trigger: "turn_end"}), do: Map.put(payload, "trigger", "turn_end")

  defp put_trigger(payload, boundary),
    do: Map.merge(payload, %{"trigger" => boundary.trigger, "round" => boundary.round})

  defp put_trigger_detail(payload, %{detail: detail}) when is_map(detail),
    do: Map.put(payload, "trigger_detail", detail)

  defp put_trigger_detail(payload, _boundary), do: payload

  defp boundary_event(events, %{trigger: "turn_end", turn: turn}) do
    case Enum.find(events, &(&1.type == "turn.completed" and &1.payload["turn"] == turn)) do
      nil -> {:error, :completed_turn_not_found}
      event -> {:ok, event}
    end
  end

  defp boundary_event(events, %{event_id: event_id}) do
    case Enum.find(events, &(&1.event_id == event_id)) do
      nil -> {:error, :boundary_event_not_found}
      event -> {:ok, event}
    end
  end

  defp source_events(events, cursor, completed_id) do
    events
    |> events_after(cursor)
    |> Enum.take_while(&(&1.id <= completed_id))
    |> Enum.reject(&(&1.type in @excluded_source_types))
  end

  defp events_after(events, nil), do: events

  defp events_after(events, cursor) do
    case Enum.split_while(events, &(&1.event_id != cursor)) do
      {_before, []} -> events
      {_before, [_cursor | rest]} -> rest
    end
  end

  defp request_body(previous, source_events, opts) do
    %{
      "model" => Keyword.fetch!(opts, :model),
      "stream" => false,
      "max_tokens" => Keyword.get(opts, :context_max_tokens, 4_096),
      "response_format" => %{"type" => "json_object"},
      "messages" => [
        %{"role" => "system", "content" => compiler_instructions()},
        %{
          "role" => "user",
          "content" =>
            Jason.encode!(%{
              "previous_projection" => ContextProjection.to_map(previous),
              "events_since_cursor" => Enum.map(source_events, &event_input/1)
            })
        }
      ]
    }
  end

  defp event_input(event) do
    %{
      "event_id" => event.event_id,
      "type" => event.type,
      "payload" => event.payload,
      "at" => DateTime.to_iso8601(event.at)
    }
  end

  defp compiler_instructions do
    caps = ContextProjection.caps()

    """
    You are Stateagent's context integrator. Return one JSON object and no prose.
    The input is the previous projection plus only the durable events since it was
    built. Return a revised projection, not an appended one: merge duplicate or
    overlapping entries (union their source_event_ids), move replaced decisions to
    superseded_decisions, drop resolved open questions and finished next actions, and
    retire facts that are stale or trivial (routine tool output, incidental log lines,
    pleasantries). Keep specific details the work may need later (numbers, names,
    identifiers, paths, error messages, user-stated requirements) even if they were
    mentioned only once. Never invent evidence.

    Size limits, enforced by truncation after you respond: conversational_summary at
    most #{caps.summary_bytes} bytes and describing the current state, not a turn-by-turn
    narrative; objective at most #{caps.objective_bytes} bytes; each string or entry text
    at most #{caps.entry_bytes} bytes; at most #{caps.list_entries} entries per list,
    #{caps.superseded_entries} superseded_decisions and #{caps.delegated_entries} per
    delegated_work state. Order every list most important first; entries past a limit
    are dropped.

    sections is an optional array of named sections for domain structure that does not
    fit a fixed field (for example "API endpoints found" or "test failures"). Each
    section is {"name": non-empty string, "entries": [{"text": non-empty string,
    "source_event_ids": [...]}]}; names must be unique. Revise sections like every other
    field: create one only when several related details need it, rename or merge
    sections as the work's shape becomes clear, and retire a section once its content
    is stale or resolved. Never repeat a fact, decision or question that a fixed field
    already holds. At most #{caps.sections} sections, #{caps.section_entries} entries per
    section and #{caps.section_name_bytes} bytes per name; order sections and their
    entries most important first. Return sections as [] when none are needed.

    Required keys: conversational_summary (non-empty string), objective
    (non-empty string), success_criteria (string array), constraints (string array), active_decisions
    (array), superseded_decisions (array), known_facts (array), delegated_work
    (object with exactly active/completed/blocked arrays), open_questions (string array),
    next_actions (string array), outcome_artifacts (array). Optional key: sections
    (array, as above). Decisions use a non-empty decision string; facts use a non-empty
    fact string and confidence of low, medium, high, or a number from 0 through 1.
    Delegated-work items use a non-empty task, objective, description, result, blocker,
    or name; artifacts use a non-empty outcome, artifact, description, or name. Every
    decision, fact, delegated-work item, outcome/artifact entry and section entry must
    contain a non-empty source_event_ids array using only event_id values present in the
    input or the previous projection.
    """
  end

  defp call_integrator(body, opts) do
    case Keyword.get(opts, :context_integration_fun) do
      fun when is_function(fun, 1) -> fun.(body)
      nil -> ChatCompletions.create_chat_completion(body)
    end
  end

  defp decode_projection(response) do
    content =
      response
      |> get_in(["choices", Access.at(0), "message", "content"])
      |> strip_json_fence()

    case Jason.decode(content || "") do
      {:ok, attrs} when is_map(attrs) -> {:ok, attrs}
      {:ok, _other} -> {:error, :projection_not_an_object}
      {:error, reason} -> {:error, {:invalid_projection_json, reason}}
    end
  end

  defp strip_json_fence(nil), do: nil

  defp strip_json_fence(content) do
    content
    |> String.trim()
    |> String.replace(~r/^```(?:json)?\s*/i, "")
    |> String.replace(~r/\s*```$/, "")
  end

  defp event_opts(
         causation_id,
         correlation_id,
         actor_type \\ :harness,
         actor_id \\ "context_compiler"
       ) do
    [
      causation_id: causation_id,
      correlation_id: correlation_id,
      provenance:
        Events.provenance(actor_type, actor_id,
          initiated_by: Events.actor(:agent, "native"),
          runner: Events.actor(:runner, "native")
        )
    ]
  end
end
