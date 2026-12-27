defmodule Stateagent.Agent.ContextCompilerTest do
  use Stateagent.DataCase, async: true

  alias Stateagent.Agent.ContextCompiler
  alias Stateagent.Agent.ContextProjection
  alias Stateagent.Events

  @model "accounts/fireworks/models/kimi-k3"

  test "integrator input excludes llm.request and the integrator's own events" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)

    {:ok, _projection, _completed_id} = integrate(session_id, ContextProjection.empty(), 1)

    assert_received {:integration_body, body}
    types = body |> input_events() |> Enum.map(& &1["type"])

    assert "llm.response" in types
    assert "tool.result" in types
    assert "session.started" in types
    refute "llm.request" in types
    refute "llm.token" in types
    refute Enum.any?(types, &String.starts_with?(&1, "context.integration."))
  end

  test "a later integration sees only events after the projection's cursor" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    {:ok, first_projection, _} = integrate(session_id, ContextProjection.empty(), 1)
    assert_received {:integration_body, _first_body}

    turn_one_ids = session_id |> Events.list_session() |> MapSet.new(& &1.event_id)

    seed_turn(session_id, 2)
    {:ok, second_projection, _} = integrate(session_id, first_projection, 2)
    assert_received {:integration_body, body}

    events = input_events(body)
    ids = Enum.map(events, & &1["event_id"])

    assert ids != []
    assert Enum.all?(ids, &(not MapSet.member?(turn_one_ids, &1)))
    assert Enum.map(events, & &1["type"]) |> Enum.count(&(&1 == "message.user")) == 1
    assert Enum.find(events, &(&1["type"] == "message.user"))["payload"]["turn"] == 2

    input = body |> integrator_input()
    assert input["previous_projection"]["version"] == 1
    assert second_projection.version == 2
  end

  test "oversized integrator output is capped observably and keeps provenance" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    caps = ContextProjection.caps()

    integration_fun = fn body ->
      source_id = body |> input_events() |> List.last() |> Map.fetch!("event_id")

      facts =
        for n <- 1..(caps.list_entries + 6) do
          %{
            "fact" => "fact #{n} " <> String.duplicate("é", caps.entry_bytes),
            "confidence" => "high",
            "source_event_ids" => [source_id]
          }
        end

      projection =
        source_id
        |> projection_attrs()
        |> Map.put("conversational_summary", String.duplicate("s", caps.summary_bytes * 3))
        |> Map.put("known_facts", facts)

      {:ok, completion(projection)}
    end

    assert {:ok, projection, completed_id} =
             ContextCompiler.integrate(session_id, ContextProjection.empty(), 1,
               model: @model,
               context_integration_fun: integration_fun
             )

    assert byte_size(projection.conversational_summary) <= caps.summary_bytes
    assert length(projection.known_facts) == caps.list_entries
    assert hd(projection.known_facts)["fact"] =~ "fact 1 "

    for fact <- projection.known_facts do
      assert byte_size(fact["fact"]) <= caps.entry_bytes
      assert String.valid?(fact["fact"])
      assert [_source_id] = fact["source_event_ids"]
    end

    completed =
      session_id |> Events.list_session() |> Enum.find(&(&1.event_id == completed_id))

    truncations = completed.payload["truncations"]

    assert %{"kind" => "bytes", "original" => original} =
             Enum.find(truncations, &(&1["field"] == "conversational_summary"))

    assert original == caps.summary_bytes * 3

    assert %{"original" => 18, "limit" => 12} =
             Enum.find(truncations, &(&1["field"] == "known_facts" and &1["kind"] == "entries"))

    assert %{"count" => 12} =
             Enum.find(
               truncations,
               &(&1["field"] == "known_facts" and &1["kind"] == "entry_bytes")
             )

    # The stored, capped projection is what restore reproduces.
    assert ContextCompiler.restore(Events.list_session(session_id)) == projection
  end

  test "output within the caps records no truncations" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)

    {:ok, _projection, completed_id} = integrate(session_id, ContextProjection.empty(), 1)

    completed =
      session_id |> Events.list_session() |> Enum.find(&(&1.event_id == completed_id))

    assert completed.payload["truncations"] == []
  end

  test "integrator sections are capped, stored with provenance and restored" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    caps = ContextProjection.caps()

    integration_fun = fn body ->
      source_id = body |> input_events() |> List.last() |> Map.fetch!("event_id")

      sections =
        for n <- 1..(caps.sections + 1) do
          %{
            "name" => "Section #{n}",
            "entries" => [%{"text" => "detail #{n}", "source_event_ids" => [source_id]}]
          }
        end

      {:ok, completion(Map.put(projection_attrs(source_id), "sections", sections))}
    end

    assert {:ok, projection, completed_id} =
             ContextCompiler.integrate(session_id, ContextProjection.empty(), 1,
               model: @model,
               context_integration_fun: integration_fun
             )

    assert length(projection.sections) == caps.sections
    assert hd(projection.sections)["name"] == "Section 1"

    completed =
      session_id |> Events.list_session() |> Enum.find(&(&1.event_id == completed_id))

    assert completed.payload["compiler_version"] == 3
    assert completed.payload["projection"]["sections"] == projection.sections

    assert [%{"field" => "sections", "kind" => "entries", "original" => original}] =
             completed.payload["truncations"]

    assert original == caps.sections + 1
    assert ContextCompiler.restore(Events.list_session(session_id)) == projection
  end

  test "the integration prompt asks for pruning and states the caps" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    {:ok, _projection, _} = integrate(session_id, ContextProjection.empty(), 1)
    assert_received {:integration_body, body}

    [%{"role" => "system", "content" => instructions} | _] = body["messages"]
    caps = ContextProjection.caps()

    assert instructions =~ "not an appended one"
    assert instructions =~ "retire facts"
    assert instructions =~ "#{caps.summary_bytes} bytes"
    assert instructions =~ "#{caps.list_entries} entries per list"
    assert instructions =~ "sections is an optional array"
    assert instructions =~ "#{caps.sections} sections"
    assert instructions =~ "retire a section"
  end

  test "turn-end integrations record trigger turn_end on every event" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    {:ok, _projection, _} = integrate(session_id, ContextProjection.empty(), 1)

    integration_events =
      session_id
      |> Events.list_session()
      |> Enum.filter(&String.starts_with?(&1.type, "context.integration."))

    assert length(integration_events) == 4
    assert Enum.all?(integration_events, &(&1.payload["trigger"] == "turn_end"))
    refute Enum.any?(integration_events, &Map.has_key?(&1.payload, "round"))
  end

  test "a mid-turn integration stops at its boundary and the turn end continues from it" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    {:ok, first, _} = integrate(session_id, ContextProjection.empty(), 1)
    assert_received {:integration_body, _}

    {:ok, _} = Events.emit(session_id, "message.user", %{"text" => "Long task", "turn" => 2})
    {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 2})
    boundary = emit_round(session_id, 2, "round-1")

    detail = %{"estimated_tokens" => 900, "threshold_tokens" => 600}

    assert {:ok, mid, mid_completed_id} =
             ContextCompiler.integrate_mid_turn(
               session_id,
               first,
               2,
               %{event_id: boundary.event_id, trigger: "threshold", round: 2, detail: detail},
               model: @model,
               context_integration_fun: integration_fun()
             )

    assert_received {:integration_body, mid_body}
    mid_types = mid_body |> input_events() |> Enum.map(& &1["type"])
    assert List.last(mid_types) == "tool.result"
    refute "turn.completed" in Enum.drop(mid_types, 1)
    assert mid.version == 2
    assert mid.source_event_cursor == boundary.event_id

    events = Events.list_session(session_id)
    mid_events = Enum.filter(events, &(&1.payload["trigger"] == "threshold"))

    assert Enum.map(mid_events, & &1.type) ==
             ~w(context.integration.started context.integration.request context.integration.response context.integration.completed)

    assert Enum.all?(mid_events, &(&1.payload["round"] == 2 and &1.payload["turn"] == 2))
    [started | _] = mid_events
    assert started.payload["trigger_detail"] == detail
    assert List.last(mid_events).event_id == mid_completed_id

    # The rest of the turn, then the turn-end integration.
    later = emit_round(session_id, 2, "round-2")
    {:ok, _} = Events.emit(session_id, "turn.completed", %{"turn" => 2})

    {:ok, final, _} = integrate(session_id, mid, 2)
    assert_received {:integration_body, final_body}
    final_ids = final_body |> input_events() |> Enum.map(& &1["event_id"])

    assert later.event_id in final_ids
    refute boundary.event_id in final_ids
    assert final.version == 3
    assert ContextCompiler.restore(Events.list_session(session_id)) == final
  end

  test "a failed mid-turn integration is recorded with its trigger" do
    session_id = unique_session_id()
    seed_turn(session_id, 1, first?: true)
    boundary = emit_round(session_id, 1, "round-x")

    assert {:error, :unavailable} =
             ContextCompiler.integrate_mid_turn(
               session_id,
               ContextProjection.empty(),
               1,
               %{event_id: boundary.event_id, trigger: "threshold", round: 3},
               model: @model,
               context_integration_fun: fn _body -> {:error, :unavailable} end
             )

    failed =
      session_id |> Events.list_session() |> Enum.find(&(&1.type == "context.integration.failed"))

    assert %{"trigger" => "threshold", "round" => 3, "stage" => "request"} = failed.payload
  end

  test "mid-turn integration accepts only mid-turn triggers" do
    assert ContextCompiler.triggers() == ~w(turn_end threshold judge checkpoint)

    assert_raise FunctionClauseError, fn ->
      ContextCompiler.integrate_mid_turn(
        "sess",
        ContextProjection.empty(),
        1,
        %{event_id: "evt", trigger: "turn_end", round: 2},
        model: @model
      )
    end
  end

  defp emit_round(session_id, turn, id) do
    {:ok, _} =
      Events.emit(session_id, "llm.response", %{
        "raw" => %{"choices" => [%{"message" => %{"role" => "assistant", "tool_calls" => []}}]},
        "turn" => turn
      })

    {:ok, _} = Events.emit(session_id, "tool.call", %{"tool_use_id" => id, "name" => "bash"})

    {:ok, result} =
      Events.emit(session_id, "tool.result", %{
        "tool_use_id" => id,
        "name" => "bash",
        "content" => "output of #{id}",
        "is_error" => false
      })

    result
  end

  defp integration_fun do
    test_pid = self()

    fn body ->
      send(test_pid, {:integration_body, body})
      source_id = body |> input_events() |> List.last() |> Map.fetch!("event_id")
      {:ok, completion(projection_attrs(source_id))}
    end
  end

  defp integrate(session_id, previous, turn) do
    test_pid = self()

    integration_fun = fn body ->
      send(test_pid, {:integration_body, body})
      source_id = body |> input_events() |> List.last() |> Map.fetch!("event_id")
      {:ok, completion(projection_attrs(source_id))}
    end

    ContextCompiler.integrate(session_id, previous, turn,
      model: @model,
      context_integration_fun: integration_fun
    )
  end

  defp seed_turn(session_id, turn, opts \\ []) do
    emit = fn type, payload -> {:ok, _} = Events.emit(session_id, type, payload) end

    if opts[:first?] do
      emit.("session.started", %{"prompt" => "Turn #{turn} prompt", "model" => @model})
    else
      emit.("message.user", %{"text" => "Turn #{turn} prompt", "turn" => turn})
    end

    emit.("turn.started", %{"turn" => turn})

    emit.("llm.request", %{
      "raw" => %{"messages" => [%{"role" => "user", "content" => "entire prior wire input"}]},
      "turn" => turn,
      "round" => 1
    })

    emit.("llm.token", %{"delta" => "tok", "turn" => turn})

    emit.("llm.response", %{
      "raw" => %{
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "Turn #{turn} done"}}]
      },
      "turn" => turn,
      "round" => 1
    })

    emit.("tool.call", %{"tool_use_id" => "call-#{turn}", "name" => "bash", "input" => %{}})

    emit.("tool.result", %{
      "tool_use_id" => "call-#{turn}",
      "name" => "bash",
      "content" => "ok",
      "is_error" => false
    })

    emit.("turn.completed", %{"turn" => turn})
  end

  defp integrator_input(body),
    do: body["messages"] |> List.last() |> Map.fetch!("content") |> Jason.decode!()

  defp input_events(body), do: integrator_input(body)["events_since_cursor"]

  defp completion(projection) do
    %{
      "choices" => [
        %{"message" => %{"role" => "assistant", "content" => Jason.encode!(projection)}}
      ]
    }
  end

  defp projection_attrs(source_id) do
    %{
      "conversational_summary" => "Summary",
      "objective" => "Objective",
      "success_criteria" => [],
      "constraints" => [],
      "active_decisions" => [%{"decision" => "Decide", "source_event_ids" => [source_id]}],
      "superseded_decisions" => [],
      "known_facts" => [
        %{"fact" => "Fact", "confidence" => "high", "source_event_ids" => [source_id]}
      ],
      "delegated_work" => %{"active" => [], "completed" => [], "blocked" => []},
      "open_questions" => [],
      "next_actions" => [],
      "outcome_artifacts" => []
    }
  end

  defp unique_session_id, do: "sess-compiler-#{System.unique_integer([:positive])}"
end
