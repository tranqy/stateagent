defmodule Stateagent.Runner.NativeMidTurnIntegrationTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent
  alias Stateagent.Agent.ContextCompiler
  alias Stateagent.Events
  alias Stateagent.LLM.ContextWindow
  alias Stateagent.Runner.Native.ContextState
  alias Stateagent.Test.ObservatoryCapabilityCatalog
  alias Stateagent.Tools

  @model "accounts/fireworks/models/kimi-k3"
  # Large enough that dropping the first turn always shrinks the request.
  @long_answer String.duplicate("first-turn detail ", 400)

  setup do
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    :ok
  end

  describe "threshold backstop" do
    test "integrates at a round boundary past the threshold and continues the turn compacted" do
      session_id = start_two_turn_session(context_window: 1_000)
      events = Events.list_session(session_id)

      mid =
        Enum.filter(
          events,
          &(String.starts_with?(&1.type, "context.integration.") and
              &1.payload["trigger"] == "threshold")
        )

      assert Enum.map(mid, & &1.type) ==
               ~w(context.integration.started context.integration.request context.integration.response context.integration.completed)

      [started | _] = mid
      mid_completed = List.last(mid)

      assert %{"turn" => 2, "round" => 2} = started.payload

      assert %{
               "model" => @model,
               "context_window" => 1_000,
               "threshold" => 0.6,
               "fraction_tokens" => 600,
               "max_tokens" => 128_000,
               "limit" => "fraction",
               "threshold_tokens" => 600,
               "estimated_tokens" => estimated
             } = started.payload["trigger_detail"]

      assert estimated >= 600

      # The mid-turn projection's cursor is the round's tool result.
      tool_result = Enum.find(events, &(&1.type == "tool.result"))
      assert mid_completed.payload["projection"]["source_event_cursor"] == tool_result.event_id
      assert mid_completed.payload["projection"]["version"] == 2

      # Round 2 of turn 2 is sent compacted, in full, caused by the integration.
      round_two =
        Enum.find(
          events,
          &(&1.type == "llm.request" and &1.payload["turn"] == 2 and &1.payload["round"] == 2)
        )

      refute Map.has_key?(round_two.payload, "history_truncated")
      assert round_two.causation_id == mid_completed.event_id

      assert [
               %{"role" => "system"},
               %{"role" => "assistant", "content" => projection},
               %{"role" => "user", "content" => "Inspect the workspace"},
               %{"role" => "assistant", "tool_calls" => [%{"id" => call_id}]},
               %{"role" => "tool", "tool_call_id" => call_id}
             ] = round_two.payload["raw"]["messages"]

      assert projection =~ "Mid-turn summary"
      refute Enum.any?(round_two.payload["raw"]["messages"], &(&1["content"] == @long_answer))

      # The turn finished and the turn-end integration built on the mid-turn one.
      turn_end =
        Enum.filter(
          events,
          &(&1.type == "context.integration.completed" and &1.payload["turn"] == 2 and
              &1.payload["trigger"] == "turn_end")
        )

      assert [final] = turn_end
      assert final.payload["projection"]["version"] == 3
      assert Enum.count(events, &(&1.type == "turn.completed")) == 2

      turn_end_started =
        Enum.find(
          events,
          &(&1.type == "context.integration.started" and &1.payload["turn"] == 2 and
              &1.payload["trigger"] == "turn_end")
        )

      assert turn_end_started.payload["previous_projection_version"] == 2
      assert turn_end_started.payload["previous_source_event_cursor"] == tool_result.event_id

      # In-memory state equals what a restart rebuilds from the log.
      state = :sys.get_state(Agent.whereis(session_id)).runner_state
      restored = ContextState.restore(events)
      assert state == restored

      assert [
               _turn_one,
               [
                 %{"role" => "user", "content" => "Inspect the workspace"},
                 %{"role" => "assistant", "tool_calls" => [_]},
                 %{"role" => "tool"},
                 %{"role" => "assistant", "content" => "Inspected."}
               ]
             ] = state.recent_turns

      assert state.projection == ContextCompiler.restore(events)
      close(session_id)
    end

    test "stays out of the way below the threshold" do
      session_id = start_two_turn_session(context_window: 10_000_000)
      events = Events.list_session(session_id)

      refute Enum.any?(events, &(&1.payload["trigger"] in ["threshold", "judge", "checkpoint"]))

      round_two =
        Enum.find(
          events,
          &(&1.type == "llm.request" and &1.payload["turn"] == 2 and &1.payload["round"] == 2)
        )

      assert round_two.payload["history_truncated"]
      close(session_id)
    end

    test "can be disabled" do
      session_id =
        start_two_turn_session(context_window: 1_000, context_integration_threshold: false)

      refute session_id
             |> Events.list_session()
             |> Enum.any?(&(&1.payload["trigger"] == "threshold"))

      close(session_id)
    end

    test "the absolute token cap fires when it is below the fraction of a large window" do
      session_id =
        start_two_turn_session(context_window: 10_000_000, context_integration_max_tokens: 600)

      assert %{
               "context_window" => 10_000_000,
               "threshold" => 0.6,
               "fraction_tokens" => 6_000_000,
               "max_tokens" => 600,
               "limit" => "max_tokens",
               "threshold_tokens" => 600,
               "estimated_tokens" => estimated
             } = threshold_detail(session_id)

      assert estimated >= 600
      close(session_id)
    end

    test "the estimate counts only the tools the persona allows" do
      limits = [context_window: 1_000, context_integration_threshold: 0.1]
      all_tools = threshold_detail(start_two_turn_session(limits))["estimated_tokens"]

      persona = %{
        "schema_version" => 1,
        "id" => 1,
        "name" => "Limited",
        "description" => nil,
        "prompt" => "Stay in bounds.",
        "composition" => "layer",
        "tool_allowlist" => ["list_dir"],
        "permission_mode_id" => nil
      }

      session_id = start_two_turn_session([persona_snapshot: persona] ++ limits)
      limited = threshold_detail(session_id)["estimated_tokens"]

      sent =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "llm.request" and &1.payload["turn"] == 2))

      assert [%{"function" => %{"name" => "list_dir"}}] = sent.payload["raw"]["tools"]

      dropped = Tools.definitions() |> Enum.reject(&(&1["name"] == "list_dir"))
      assert all_tools - limited > ContextWindow.estimate_tokens(dropped) / 2
    end

    test "the cap applies on its own when the fraction is disabled" do
      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          context_integration_threshold: false,
          context_integration_max_tokens: 600
        )

      assert %{"threshold" => nil, "fraction_tokens" => nil, "limit" => "max_tokens"} =
               threshold_detail(session_id)

      close(session_id)
    end

    test "the cap falls back to application config and can be disabled there" do
      previous = Application.fetch_env(:stateagent, :context_integration_max_tokens)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:stateagent, :context_integration_max_tokens, value)
          :error -> Application.delete_env(:stateagent, :context_integration_max_tokens)
        end
      end)

      Application.put_env(:stateagent, :context_integration_max_tokens, 600)
      session_id = start_two_turn_session(context_window: 10_000_000)
      assert %{"max_tokens" => 600, "limit" => "max_tokens"} = threshold_detail(session_id)
      close(session_id)

      # The option wins over config; `nil` disables the cap, leaving the
      # fraction, which a 10M window never reaches here.
      session_id =
        start_two_turn_session(context_window: 10_000_000, context_integration_max_tokens: nil)

      assert threshold_detail(session_id) == nil
      close(session_id)

      Application.put_env(:stateagent, :context_integration_max_tokens, false)
      session_id = start_two_turn_session(context_window: 10_000_000)
      assert threshold_detail(session_id) == nil
      close(session_id)
    end

    test "a failed mid-turn integration keeps the turn going and gives up after two" do
      integration_fun = fn body ->
        input = integrator_input(body)

        if mid_turn_request?(input),
          do: {:error, :integrator_down},
          else: {:ok, completion(projection_attrs(input, "Turn summary"))}
      end

      session_id =
        start_two_turn_session(
          context_window: 1_000,
          tool_rounds: 4,
          context_integration_fun: integration_fun
        )

      events = Events.list_session(session_id)

      failed =
        Enum.filter(
          events,
          &(&1.type == "context.integration.failed" and &1.payload["trigger"] == "threshold")
        )

      assert Enum.map(failed, & &1.payload["round"]) == [2, 3]
      assert Enum.count(events, &(&1.type == "turn.completed")) == 2

      # Uncompacted: follow-up rounds stay deltas of the turn's first request.
      assert events
             |> Enum.filter(
               &(&1.type == "llm.request" and &1.payload["turn"] == 2 and &1.payload["round"] > 1)
             )
             |> Enum.all?(& &1.payload["history_truncated"])

      close(session_id)
    end
  end

  describe "checkpoint tool" do
    test "integrates at the boundary after a checkpoint call and continues compacted" do
      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          round_tools: ["list_dir", {"checkpoint", ~s({"completed":"Listed the workspace"})}]
        )

      events = Events.list_session(session_id)

      mid =
        Enum.filter(
          events,
          &(String.starts_with?(&1.type, "context.integration.") and
              &1.payload["trigger"] == "checkpoint")
        )

      assert Enum.map(mid, & &1.type) ==
               ~w(context.integration.started context.integration.request context.integration.response context.integration.completed)

      [started | _] = mid
      completed = List.last(mid)

      assert %{"turn" => 2, "round" => 3} = started.payload

      assert started.payload["trigger_detail"] == %{
               "tool_use_id" => "call-2",
               "completed" => "Listed the workspace",
               "checkpoint" => 1,
               "max_checkpoints" => 3
             }

      # The checkpoint's own tool result is the cursor: the sub-task is covered.
      checkpoint_result =
        Enum.find(events, &(&1.type == "tool.result" and &1.payload["name"] == "checkpoint"))

      assert checkpoint_result.payload["content"] == "Checkpoint noted: Listed the workspace"
      assert completed.payload["projection"]["source_event_cursor"] == checkpoint_result.event_id

      round_three =
        Enum.find(
          events,
          &(&1.type == "llm.request" and &1.payload["turn"] == 2 and &1.payload["round"] == 3)
        )

      assert round_three.causation_id == completed.event_id

      # The list_dir round is gone; only the checkpoint round stays raw.
      assert [
               %{"role" => "system"},
               %{"role" => "assistant", "content" => projection},
               %{"role" => "user", "content" => "Inspect the workspace"},
               %{
                 "role" => "assistant",
                 "tool_calls" => [%{"id" => "call-2", "function" => %{"name" => "checkpoint"}}]
               },
               %{"role" => "tool", "tool_call_id" => "call-2"}
             ] = round_three.payload["raw"]["messages"]

      assert projection =~ "Mid-turn summary"
      assert Enum.count(events, &(&1.type == "turn.completed")) == 2

      state = :sys.get_state(Agent.whereis(session_id)).runner_state
      assert state == ContextState.restore(events)
      close(session_id)
    end

    test "is rate-limited per turn" do
      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          context_integration_max_checkpoints: 1,
          round_tools: ["list_dir", "checkpoint", "list_dir", "checkpoint"]
        )

      assert [%{"tool_use_id" => "call-2", "checkpoint" => 1, "max_checkpoints" => 1}] =
               checkpoint_details(session_id)

      close(session_id)
    end

    test "the limit falls back to application config and can be disabled" do
      previous = Application.fetch_env(:stateagent, :context_integration_max_checkpoints)

      on_exit(fn ->
        case previous do
          {:ok, value} ->
            Application.put_env(:stateagent, :context_integration_max_checkpoints, value)

          :error ->
            Application.delete_env(:stateagent, :context_integration_max_checkpoints)
        end
      end)

      Application.put_env(:stateagent, :context_integration_max_checkpoints, false)

      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          round_tools: ["list_dir", "checkpoint"]
        )

      assert checkpoint_details(session_id) == []
      close(session_id)

      # The option wins over config.
      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          context_integration_max_checkpoints: 2,
          round_tools: ["list_dir", "checkpoint"]
        )

      assert [%{"max_checkpoints" => 2}] = checkpoint_details(session_id)
      close(session_id)
    end

    test "a round without a checkpoint call does not trigger it" do
      session_id =
        start_two_turn_session(context_window: 10_000_000, round_tools: ["list_dir", "list_dir"])

      assert checkpoint_details(session_id) == []
      close(session_id)
    end
  end

  describe "checkpoint tool offer" do
    test "a summary session offers it in the tools list and the system prompt" do
      session_id = start_two_turn_session(context_window: 10_000_000)
      request = first_request(session_id)

      assert "checkpoint" in request_tool_names(request)
      assert system_tool_list(request) =~ "checkpoint"
      close(session_id)
    end

    test "a summary session with checkpoints disabled does not offer it" do
      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          context_integration_max_checkpoints: false
        )

      request = first_request(session_id)
      refute "checkpoint" in request_tool_names(request)
      refute system_tool_list(request) =~ "checkpoint"
      assert "list_dir" in request_tool_names(request)
      close(session_id)
    end

    test "a full_conversation session does not offer it and refuses a call to it" do
      session_id = "sess-no-checkpoint-#{System.unique_integer([:positive])}"
      counter = :counters.new(1, [:atomics])

      stub_llm(fn conn, body ->
        :counters.add(counter, 1, 1)

        response =
          if :counters.get(counter, 1) == 1,
            do: tool_response("call-1", "checkpoint", "{}"),
            else: stop_response("Done.")

        Stateagent.LLMStubs.respond(conn, body, response)
      end)

      assert {:ok, ^session_id} =
               start_session("Do the work", session_id: session_id, stream: false)

      assert :ok = Agent.await_idle(session_id, 5_000)
      events = Events.list_session(session_id)
      request = first_request(session_id)

      refute "checkpoint" in request_tool_names(request)
      refute system_tool_list(request) =~ "checkpoint"

      result = Enum.find(events, &(&1.type == "tool.result"))
      assert %{"name" => "checkpoint", "is_error" => true} = result.payload
      assert result.payload["content"] == "Unknown tool: checkpoint"

      assert Enum.any?(
               events,
               &(&1.type == "error" and &1.payload["reason"] == "unknown_tool")
             )

      refute Enum.any?(events, &String.starts_with?(&1.type, "context.integration."))
      close(session_id)
    end
  end

  describe "seam judge" do
    test "is off by default: no judge call, no judge event" do
      session_id = start_two_turn_session(context_window: 10_000_000, tool_rounds: 2)
      refute Enum.any?(Events.list_session(session_id), &(&1.type == "context.integration.judge"))
      close(session_id)
    end

    test "a yes at or above the threshold integrates with trigger judge" do
      test_pid = self()

      client = fn body, _settings ->
        send(test_pid, {:judged, body})
        {:ok, judge_answer(0.91)}
      end

      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          seam_judge: [enabled: true, client: client, threshold: 0.9, model: "kev-4b"]
        )

      assert_received {:judged, body}
      assert body["model"] == "kev-4b"
      assert body["state"] =~ "Objective:\nInspect the workspace"
      assert body["state"] =~ "call list_dir"

      events = Events.list_session(session_id)
      tool_result = Enum.find(events, &(&1.type == "tool.result"))

      assert [judged] = Enum.filter(events, &(&1.type == "context.integration.judge"))
      assert judged.causation_id == tool_result.event_id

      assert %{
               "trigger" => "judge",
               "turn" => 2,
               "round" => 2,
               "model" => "kev-4b",
               "threshold" => 0.9,
               "probability" => 0.91,
               "decision" => "integrate",
               "error" => nil,
               "raw" => %{"request" => ^body, "response" => %{"answers" => _}}
             } = judged.payload

      started =
        Enum.find(
          events,
          &(&1.type == "context.integration.started" and &1.payload["trigger"] == "judge")
        )

      assert %{"turn" => 2, "round" => 2} = started.payload

      assert %{
               "model" => "kev-4b",
               "probability" => 0.91,
               "threshold" => 0.9,
               "judge_event_id" => judge_event_id
             } = started.payload["trigger_detail"]

      assert judge_event_id == judged.event_id

      assert Enum.any?(
               events,
               &(&1.type == "context.integration.completed" and &1.payload["trigger"] == "judge")
             )

      # The integrator never reads judge events.
      request =
        Enum.find(
          events,
          &(&1.type == "context.integration.request" and &1.payload["trigger"] == "judge")
        )

      refute judged.event_id in request.payload["source_event_ids"]

      state = :sys.get_state(Agent.whereis(session_id)).runner_state
      assert state == ContextState.restore(events)
      close(session_id)
    end

    test "a no below the threshold keeps the turn going uncompacted" do
      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          tool_rounds: 2,
          seam_judge: [enabled: true, client: fn _, _ -> {:ok, judge_answer(0.4)} end]
        )

      events = Events.list_session(session_id)
      judged = Enum.filter(events, &(&1.type == "context.integration.judge"))

      assert Enum.map(judged, &{&1.payload["round"], &1.payload["decision"]}) ==
               [{2, "skip"}, {3, "skip"}]

      refute Enum.any?(
               events,
               &(&1.payload["trigger"] == "judge" and &1.type != "context.integration.judge")
             )

      close(session_id)
    end

    test "failures fall back to the threshold and stop asking after two" do
      test_pid = self()

      client = fn _body, _settings ->
        send(test_pid, :asked)
        {:error, :kev_down}
      end

      session_id =
        start_two_turn_session(
          context_window: 10_000_000,
          tool_rounds: 4,
          seam_judge: [enabled: true, client: client]
        )

      events = Events.list_session(session_id)
      judged = Enum.filter(events, &(&1.type == "context.integration.judge"))

      assert Enum.map(judged, & &1.payload["decision"]) == ["failed", "failed"]
      assert Enum.all?(judged, &(&1.payload["error"] =~ "kev_down"))
      assert Enum.all?(judged, &is_nil(&1.payload["probability"]))
      assert_received :asked
      assert_received :asked
      refute_received :asked
      assert Enum.count(events, &(&1.type == "turn.completed")) == 2
      close(session_id)

      # With the judge failing, the threshold backstop still fires.
      session_id =
        start_two_turn_session(
          context_window: 1_000,
          seam_judge: [enabled: true, client: client]
        )

      assert threshold_detail(session_id)
      close(session_id)
    end

    test "the judge is not asked when integrating could not shrink the request" do
      test_pid = self()

      client = fn _body, _settings ->
        send(test_pid, :asked)
        {:ok, judge_answer(0.99)}
      end

      session_id = "sess-judge-first-#{System.unique_integer([:positive])}"
      stub_rounds(1)

      assert {:ok, ^session_id} =
               start_session("Inspect the workspace",
                 session_id: session_id,
                 context_strategy: :summary_working_memory,
                 context_integration_fun: summary_integration_fun(),
                 seam_judge: [enabled: true, client: client],
                 stream: false
               )

      assert :ok = Agent.await_idle(session_id, 5_000)
      refute_received :asked
      close(session_id)
    end
  end

  describe "first-turn pause" do
    test "a paused first summary turn extends into a summary context state" do
      session_id = "sess-mid-pause-#{System.unique_integer([:positive])}"
      stub_rounds(1)

      assert {:ok, ^session_id} =
               start_session("Inspect the workspace",
                 session_id: session_id,
                 context_strategy: :summary_working_memory,
                 context_integration_fun: summary_integration_fun(),
                 max_turns: 1
               )

      assert :ok = Agent.await_idle(session_id, 5_000)
      assert Enum.any?(Events.list_session(session_id), &(&1.type == "turn.paused"))

      assert :ok = Agent.extend_turn(session_id, 10)
      assert :ok = Agent.await_idle(session_id, 5_000)

      assert %ContextState{} = :sys.get_state(Agent.whereis(session_id)).runner_state
      close(session_id)
    end
  end

  defp first_request(session_id) do
    session_id |> Events.list_session() |> Enum.find(&(&1.type == "llm.request"))
  end

  defp request_tool_names(request),
    do: Enum.map(request.payload["raw"]["tools"], & &1["function"]["name"])

  defp system_tool_list(request) do
    [%{"role" => "system", "content" => system} | _] = request.payload["raw"]["messages"]
    [line] = Regex.run(~r/Available tools: [^\n]*/, system)
    line
  end

  defp judge_answer(p), do: %{"answers" => %{"seam" => %{"type" => "noul", "noul" => p}}}

  defp checkpoint_details(session_id) do
    session_id
    |> Events.list_session()
    |> Enum.filter(
      &(&1.type == "context.integration.started" and &1.payload["trigger"] == "checkpoint")
    )
    |> Enum.map(& &1.payload["trigger_detail"])
  end

  defp threshold_detail(session_id) do
    session_id
    |> Events.list_session()
    |> Enum.find(
      &(&1.type == "context.integration.started" and &1.payload["trigger"] == "threshold")
    )
    |> case do
      nil -> nil
      started -> started.payload["trigger_detail"]
    end
  end

  # Turn 1: one long answer, no tools. Turn 2: one tool round per
  # `round_tools` entry (default: `tool_rounds` list_dir rounds), then a final
  # answer. An entry is a tool name or `{name, arguments_json}`.
  defp start_two_turn_session(opts) do
    session_id = "sess-mid-turn-#{System.unique_integer([:positive])}"
    {tool_rounds, opts} = Keyword.pop(opts, :tool_rounds, 1)
    {round_tools, opts} = Keyword.pop(opts, :round_tools, List.duplicate("list_dir", tool_rounds))
    {integration_fun, opts} = Keyword.pop(opts, :context_integration_fun)

    stub_two_turns(round_tools)

    assert {:ok, ^session_id} =
             start_session(
               "Tell me everything",
               [
                 session_id: session_id,
                 context_strategy: :summary_working_memory,
                 context_integration_fun: integration_fun || summary_integration_fun(),
                 # One SSE chunk per word of the long answer is slow and
                 # irrelevant here.
                 stream: false
               ] ++ opts
             )

    assert :ok = Agent.await_idle(session_id, 5_000)
    assert :ok = Agent.send_message(session_id, "Inspect the workspace")
    assert :ok = Agent.await_idle(session_id, 5_000)
    session_id
  end

  defp stub_two_turns(round_tools) do
    counter = :counters.new(1, [:atomics])

    stub_llm(fn conn, body ->
      last_user = body["messages"] |> Enum.filter(&(&1["role"] == "user")) |> List.last()

      response =
        if last_user["content"] == "Tell me everything" do
          stop_response(@long_answer)
        else
          :counters.add(counter, 1, 1)
          round = :counters.get(counter, 1)

          case Enum.at(round_tools, round - 1) do
            nil -> stop_response("Inspected.")
            {name, arguments} -> tool_response("call-#{round}", name, arguments)
            "list_dir" -> list_dir_response("call-#{round}")
            name -> tool_response("call-#{round}", name, "{}")
          end
        end

      Stateagent.LLMStubs.respond(conn, body, response)
    end)
  end

  defp stub_rounds(tool_rounds) do
    counter = :counters.new(1, [:atomics])

    stub_llm(fn conn, body ->
      :counters.add(counter, 1, 1)
      round = :counters.get(counter, 1)

      response =
        if round <= tool_rounds,
          do: list_dir_response("call-#{round}"),
          else: stop_response("Inspected.")

      Stateagent.LLMStubs.respond(conn, body, response)
    end)
  end

  defp summary_integration_fun do
    fn body ->
      input = integrator_input(body)
      summary = if mid_turn_request?(input), do: "Mid-turn summary", else: "Turn summary"
      {:ok, completion(projection_attrs(input, summary))}
    end
  end

  # A mid-turn integration's input ends at a tool result, not turn.completed.
  defp mid_turn_request?(input) do
    List.last(input["events_since_cursor"])["type"] == "tool.result"
  end

  defp integrator_input(body),
    do: body["messages"] |> List.last() |> Map.fetch!("content") |> Jason.decode!()

  defp projection_attrs(input, summary) do
    source_id = input["events_since_cursor"] |> List.last() |> Map.fetch!("event_id")

    %{
      "conversational_summary" => summary,
      "objective" => "Inspect the workspace",
      "success_criteria" => [],
      "constraints" => [],
      "active_decisions" => [],
      "superseded_decisions" => [],
      "known_facts" => [
        %{"fact" => summary, "confidence" => "high", "source_event_ids" => [source_id]}
      ],
      "delegated_work" => %{"active" => [], "completed" => [], "blocked" => []},
      "open_questions" => [],
      "next_actions" => [],
      "outcome_artifacts" => []
    }
  end

  defp completion(projection) do
    %{
      "choices" => [
        %{
          "finish_reason" => "stop",
          "message" => %{"role" => "assistant", "content" => Jason.encode!(projection)}
        }
      ]
    }
  end

  defp start_session(prompt, opts) do
    opts = Keyword.put_new(opts, :capability_loader, ObservatoryCapabilityCatalog)

    case Agent.start_session(prompt, opts) do
      {:error, {:permission_acknowledgement_required, acknowledgement}} ->
        Agent.start_session(
          prompt,
          Keyword.put(opts, :permission_acknowledgement, acknowledgement)
        )

      result ->
        result
    end
  end

  defp close(session_id) do
    pid = Agent.whereis(session_id)
    ref = Process.monitor(pid)
    assert :ok = Agent.close(session_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp stub_llm(fun) do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      fun.(conn, Jason.decode!(raw))
    end)
  end

  defp stop_response(text) do
    %{
      "id" => "chatcmpl-stop",
      "object" => "chat.completion",
      "model" => @model,
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "stop",
          "message" => %{"role" => "assistant", "content" => text}
        }
      ],
      "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
    }
  end

  defp list_dir_response(id), do: tool_response(id, "list_dir", ~s({"path":"."}))

  defp tool_response(id, name, arguments) do
    %{
      "id" => "chatcmpl-tool",
      "object" => "chat.completion",
      "model" => @model,
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "tool_calls",
          "message" => %{
            "role" => "assistant",
            "content" => "",
            "tool_calls" => [
              %{
                "id" => id,
                "type" => "function",
                "function" => %{"name" => name, "arguments" => arguments}
              }
            ]
          }
        }
      ],
      "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 15, "total_tokens" => 25}
    }
  end
end
