defmodule Stateagent.Agent.SessionTest do
  use Stateagent.DataCase, async: false

  import Stateagent.Test.OSHelpers

  alias Stateagent.Agent
  alias Stateagent.Agent.ContextCompiler
  alias Stateagent.Agent.SessionStart
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Personas
  alias Stateagent.Projects
  alias Stateagent.Runner.Native.ContextState
  alias Stateagent.Test.ObservatoryCapabilityCatalog
  alias Stateagent.Test.OpaqueRunner
  alias Stateagent.Test.ZombieRunner
  alias Stateagent.Workspaces.Error
  alias Stateagent.Workspaces.Workspace

  @model "accounts/fireworks/models/kimi-k3"

  setup do
    # The loop runs in a task spawned by the session process — outside the
    # test's $callers chain — so the Req stub must be shared.
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    :ok
  end

  # Most lifecycle tests exercise behavior after launch rather than the public
  # broad-permission gate. Bind the required acknowledgement to a stable test
  # session id, then retry the otherwise side-effect-free rejected preflight.
  defp start_session(prompt, opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :session_id, &Agent.generate_session_id/0)

    opts =
      if Keyword.get(opts, :runner, Stateagent.Runner.Native) == Stateagent.Runner.Native,
        do: Keyword.put_new(opts, :capability_loader, ObservatoryCapabilityCatalog),
        else: opts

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

  defp stub_llm(fun) do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      fun.(conn, Jason.decode!(raw))
    end)
  end

  # llm.token events (one per streamed delta chunk) interleave between
  # llm.request and llm.response; ordering assertions target the
  # structural skeleton.
  defp structural_types(events) do
    events
    |> Enum.reject(&(&1.type == "llm.token" or String.starts_with?(&1.type, "selection.")))
    |> Enum.map(& &1.type)
  end

  # Stub whose first response blocks until the test says :go, so the test
  # can observe the session mid-turn deterministically.
  defp stub_blocking_llm(test_pid) do
    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request_started, self()})

      receive do
        :go -> Stateagent.LLMStubs.respond(conn, body, stop_response("Hello there."))
      end
    end)
  end

  # Multi-turn stub: answers by how many user messages the request carries,
  # mirroring every request body to the test process.
  defp stub_multi_turn(test_pid) do
    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      case Enum.count(body["messages"], &(&1["role"] == "user")) do
        1 -> Stateagent.LLMStubs.respond(conn, body, stop_response("2+2 equals 4."))
        2 -> Stateagent.LLMStubs.respond(conn, body, stop_response("Four."))
      end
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

  defp integration_response(request_body, summary) do
    input = request_body["messages"] |> List.last() |> Map.fetch!("content") |> Jason.decode!()
    events = input["events_since_cursor"]

    source_id =
      events |> Enum.find(&(Map.get(&1, "type") == "turn.completed")) |> Map.fetch!("event_id")

    projection = %{
      "conversational_summary" => summary,
      "objective" => "Complete the requested work",
      "success_criteria" => ["The next turn keeps the required context"],
      "constraints" => ["Keep the event log complete"],
      "active_decisions" => [
        %{"decision" => "Use compiled context", "source_event_ids" => [source_id]}
      ],
      "superseded_decisions" => [],
      "known_facts" => [
        %{"fact" => summary, "confidence" => "high", "source_event_ids" => [source_id]}
      ],
      "delegated_work" => %{"active" => [], "completed" => [], "blocked" => []},
      "open_questions" => [],
      "next_actions" => ["Continue with the next user message"],
      "outcome_artifacts" => []
    }

    {:ok,
     %{
       "choices" => [
         %{
           "finish_reason" => "stop",
           "message" => %{"role" => "assistant", "content" => Jason.encode!(projection)}
         }
       ]
     }}
  end

  defp bash_tool_calls_response(command, id \\ "call_1") do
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
                "function" => %{
                  "name" => "bash",
                  "arguments" => Jason.encode!(%{"command" => command})
                }
              }
            ]
          }
        }
      ],
      "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 15, "total_tokens" => 25}
    }
  end

  defp list_dir_tool_calls_response(id) do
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
                "function" => %{
                  "name" => "list_dir",
                  "arguments" => Jason.encode!(%{"path" => "."})
                }
              }
            ]
          }
        }
      ],
      "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 15, "total_tokens" => 25}
    }
  end

  # Stub for the permission-gate tests: first round asks for a bash call,
  # second round stops. Request bodies are mirrored to the test process.
  defp stub_bash_flow(test_pid, command) do
    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      # Count non-system messages: the loop prepends the assembled default
      # system prompt (Stateagent.Agent.SystemPrompt).
      case Enum.count(body["messages"], &(&1["role"] != "system")) do
        1 -> Stateagent.LLMStubs.respond(conn, body, bash_tool_calls_response(command))
        3 -> Stateagent.LLMStubs.respond(conn, body, stop_response("All done."))
      end
    end)
  end

  defp monitor_session(session_id) do
    pid = Agent.whereis(session_id)
    assert is_pid(pid)
    {pid, Process.monitor(pid)}
  end

  defp await_idle(session_id), do: assert(:ok = Agent.await_idle(session_id, 5_000))

  defp start_waiter(session_id, timeout, tag \\ make_ref()) do
    test_pid = self()

    child_spec = %{
      id: make_ref(),
      start:
        {Task, :start_link,
         [
           fn ->
             send(test_pid, {:idle_wait_result, tag, Agent.await_idle(session_id, timeout)})
           end
         ]},
      restart: :temporary
    }

    {start_supervised!(child_spec), tag}
  end

  defp close_and_down(session_id) do
    {pid, ref} = monitor_session(session_id)
    assert :ok = Agent.close(session_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  describe "lifecycle" do
    test "await_idle is immediate for idle sessions and reports unknown sessions" do
      assert {:error, :not_found} = Agent.await_idle("sess-does-not-exist", 0)

      assert {:ok, session_id} =
               start_session("already idle",
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      assert_receive {:opaque_first_turn, "already idle", _opaque}
      assert :ok = Agent.await_idle(session_id, 5_000)
      assert :ok = Agent.await_idle(session_id, 0)
      assert :ok = Stateagent.Agent.Session.await_idle(Agent.whereis(session_id), 0)
      close_and_down(session_id)
    end

    test "await_idle resolves all requests only after continuation state is installed" do
      session_id = "sess-await-install-#{Ecto.UUID.generate()}"

      assert {:ok, ^session_id} =
               start_session("controlled",
                 session_id: session_id,
                 runner: OpaqueRunner,
                 test_pid: self(),
                 await_idle_control: true
               )

      assert_receive {:opaque_turn_ready, runner_pid, opaque_state}
      {_waiter_one, one} = start_waiter(session_id, 5_000, :one)
      {_waiter_two, two} = start_waiter(session_id, :infinity, :two)
      _ = :sys.get_state(Agent.whereis(session_id))

      {:ok, completed} = Events.emit(session_id, "turn.completed", %{"turn" => 1})
      refute_receive {:idle_wait_result, _, _}

      returned_state = {:installed_after, opaque_state, completed.event_id}
      send(runner_pid, {:finish_turn, {:recoverable, returned_state}})

      assert_receive {:idle_wait_result, ^one, :ok}, 5_000
      assert_receive {:idle_wait_result, ^two, :ok}, 5_000

      state = :sys.get_state(Agent.whereis(session_id))
      assert state.task == nil
      assert state.runner_state == returned_state
      assert state.paused_reason == nil
      assert state.last_event_id == completed.event_id
      assert is_reference(state.idle_timer)
      assert state.idle_waiters == %{}
      assert state.idle_waiter_monitors == %{}
      close_and_down(session_id)
    end

    test "await_idle timeout and caller exit clean only their own requests" do
      assert {:ok, session_id} =
               start_session("controlled",
                 runner: OpaqueRunner,
                 test_pid: self(),
                 await_idle_control: true
               )

      assert_receive {:opaque_turn_ready, runner_pid, _opaque_state}
      assert {:error, :timeout} = Agent.await_idle(session_id, 0)

      {abandoned, _tag} = start_waiter(session_id, :infinity, :abandoned)
      {_survivor, survivor_tag} = start_waiter(session_id, :infinity, :survivor)
      _ = :sys.get_state(Agent.whereis(session_id))

      abandoned_ref = Process.monitor(abandoned)
      Process.exit(abandoned, :kill)
      assert_receive {:DOWN, ^abandoned_ref, :process, ^abandoned, :killed}

      send(runner_pid, {:finish_turn, :success})
      assert_receive {:idle_wait_result, ^survivor_tag, :ok}, 5_000

      state = :sys.get_state(Agent.whereis(session_id))
      assert state.idle_waiters == %{}
      assert state.idle_waiter_monitors == %{}
      refute_receive {:idle_wait_result, :abandoned, _}
      close_and_down(session_id)
    end

    test "await_idle bounds requests and keeps same-caller request refs distinct" do
      assert {:ok, session_id} =
               start_session("controlled",
                 runner: OpaqueRunner,
                 test_pid: self(),
                 await_idle_control: true
               )

      assert_receive {:opaque_turn_ready, runner_pid, _opaque_state}

      request_refs = for _index <- 1..256, do: make_ref()

      Enum.each(request_refs, fn request_ref ->
        send(Agent.whereis(session_id), {:await_idle, self(), request_ref, :infinity})
      end)

      _ = :sys.get_state(Agent.whereis(session_id))
      overflow_ref = make_ref()
      send(Agent.whereis(session_id), {:await_idle, self(), overflow_ref, :infinity})
      assert_receive {:session_idle, ^overflow_ref, {:error, :too_many_waiters}}

      send(runner_pid, {:finish_turn, :success})

      Enum.each(request_refs, fn request_ref ->
        assert_receive {:session_idle, ^request_ref, :ok}, 5_000
      end)

      state = :sys.get_state(Agent.whereis(session_id))
      assert state.idle_waiters == %{}
      assert state.idle_waiter_monitors == %{}
      close_and_down(session_id)
    end

    @tag :capture_log
    test "await_idle returns cancellation, runner failure, crash, and unexpected death outcomes" do
      scenarios = [
        {:cancelled, fn session_id, _runner_pid -> Agent.cancel(session_id) end},
        {{:turn_failed, :fatal},
         fn _session_id, runner_pid ->
           send(runner_pid, {:finish_turn, {:error, :fatal}})
         end},
        {{:turn_crashed, :opaque_runner_crash},
         fn _session_id, runner_pid ->
           send(runner_pid, {:finish_turn, :crash})
         end},
        {{:session_terminated, :killed},
         fn session_id, _runner_pid ->
           Process.exit(Agent.whereis(session_id), :kill)
         end}
      ]

      Enum.each(scenarios, fn {expected, finish} ->
        session_id = "sess-await-outcome-#{Ecto.UUID.generate()}"

        assert {:ok, ^session_id} =
                 start_session("controlled",
                   session_id: session_id,
                   runner: OpaqueRunner,
                   test_pid: self(),
                   await_idle_control: true,
                   cancel_grace_ms: 0
                 )

        assert_receive {:opaque_turn_ready, runner_pid, _opaque_state}
        {_waiter, tag} = start_waiter(session_id, :infinity)
        _ = :sys.get_state(Agent.whereis(session_id))
        finish.(session_id, runner_pid)
        assert_receive {:idle_wait_result, ^tag, {:error, ^expected}}, 5_000
      end)
    end

    test "graceful Session termination resolves and cleans all pending waiters" do
      assert {:ok, session_id} =
               start_session("controlled",
                 runner: OpaqueRunner,
                 test_pid: self(),
                 await_idle_control: true
               )

      assert_receive {:opaque_turn_ready, runner_pid, _opaque_state}
      {_finite_waiter, finite_tag} = start_waiter(session_id, 5_000, :finite)
      {_infinite_waiter, infinite_tag} = start_waiter(session_id, :infinity, :infinite)
      session_pid = Agent.whereis(session_id)
      _ = :sys.get_state(session_pid)

      # A terminated session takes its parked turn task with it (the
      # terminate-time cancel sequence) instead of leaking running turns.
      runner_ref = Process.monitor(runner_pid)

      assert :ok = GenServer.stop(session_pid, :shutdown)
      assert_receive {:idle_wait_result, ^finite_tag, {:error, {:session_terminated, :shutdown}}}

      assert_receive {:idle_wait_result, ^infinite_tag,
                      {:error, {:session_terminated, :shutdown}}}

      refute_receive {:idle_wait_result, ^finite_tag, _duplicate}
      refute_receive {:idle_wait_result, ^infinite_tag, _duplicate}
      assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :killed}, 5_000
    end

    test "successful fresh start acknowledges a durable prompt before runner work" do
      session_id = "sess-start-ack-#{Ecto.UUID.generate()}"

      assert {:ok, ^session_id} =
               start_session("Keep this prompt",
                 session_id: session_id,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      events = Events.list_session(session_id)
      resolved = Enum.find(events, &(&1.type == "workspace.resolved"))
      started = Enum.find(events, &(&1.type == "session.started"))

      assert started.payload["prompt"] == "Keep this prompt"
      assert started.causation_id == resolved.event_id
      assert started.correlation_id
      assert structural_types(events) |> Enum.take(2) == ~w(workspace.resolved session.started)

      assert_receive {:opaque_first_turn, "Keep this prompt", _opaque}
      await_idle(session_id)
      close_and_down(session_id)
    end

    test "a session completes its first turn, goes idle, and closes on demand" do
      stub_blocking_llm(self())

      assert {:ok, session_id} = start_session("Say hello")
      assert_receive {:llm_request_started, llm_pid}, 5_000

      pid = Agent.whereis(session_id)
      assert Agent.alive?(session_id)

      children = DynamicSupervisor.which_children(Stateagent.SessionSupervisor)
      assert Enum.any?(children, fn {_, child_pid, _, _} -> child_pid == pid end)

      send(llm_pid, :go)
      await_idle(session_id)

      # The turn is over but the session survives it, holding the history.
      assert Agent.alive?(session_id)
      assert :sys.get_state(pid).runner_state != nil

      close_and_down(session_id)

      events = Events.list_session(session_id)
      types = structural_types(events)

      assert types == ~w(
               workspace.resolved
               session.started
               turn.started llm.request llm.response turn.completed
               session.ended
             )

      ended = List.last(events)
      assert ended.payload["reason"] == "closed"
      assert ended.payload["stop_reason"] == "closed"
    end

    test "a second session with the same id is rejected" do
      stub_blocking_llm(self())

      assert {:ok, session_id} = start_session("First")
      assert_receive {:llm_request_started, llm_pid}, 5_000

      assert {:error, :already_started} = start_session("Second", session_id: session_id)

      send(llm_pid, :go)
      await_idle(session_id)
      close_and_down(session_id)
    end

    test "commands against an unknown session return not_found" do
      assert {:error, :not_found} = Agent.cancel("sess-does-not-exist")
      assert {:error, :not_found} = Agent.close("sess-does-not-exist")
      assert {:error, :not_found} = Agent.send_message("sess-does-not-exist", "hi")
      assert {:error, :not_found} = Agent.decide("sess-does-not-exist", "call_1", :allow)
    end

    @tag :capture_log
    test "a crashing loop task emits a trailing error event and the session terminates" do
      test_pid = self()

      stub_llm(fn _conn, _body ->
        send(test_pid, {:llm_request_started, self()})

        receive do
          # The stub runs in the turn task, so this crashes the loop.
          :go -> raise "llm stub exploded"
        end
      end)

      assert {:ok, session_id} = start_session("Crash me", stream: false)
      assert_receive {:llm_request_started, llm_pid}, 5_000

      {pid, ref} = monitor_session(session_id)
      send(llm_pid, :go)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      events = Events.list_session(session_id)
      last = List.last(events)
      assert last.type == "error"
      assert last.payload["stage"] == "session"
      assert last.payload["reason"] == "loop_crashed"
      refute Enum.any?(events, &(&1.type == "session.ended"))
    end

    @tag :capture_log
    test "a crashing turn task has its recorded OS trees reaped" do
      assert {:ok, session_id} =
               start_session("Zombie", runner: ZombieRunner, test_pid: self())

      assert_receive {:zombie_spawned, os_pid, task_pid}, 5_000

      on_exit(fn -> kill_tree(os_pid) end)

      {pid, ref} = monitor_session(session_id)
      send(task_pid, :crash)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      # The crashed task took its Cancel registration with it; the durable
      # spawn record must still lead the session to the tree.
      await_os_dead([os_pid])

      events = Events.list_session(session_id)
      assert Enum.any?(events, &(&1.type == "error" and &1.payload["reason"] == "loop_crashed"))

      reaped = Enum.filter(events, &(&1.type == "os.reaped"))
      assert [%{payload: payload}] = reaped
      assert payload["os_pid"] == os_pid
      assert payload["reason"] == "task_crash"
      assert payload["outcome"] == "terminated"
    end

    @tag :capture_log
    test "an unrecoverable turn error (api_error) terminates the session without session.ended" do
      stub_llm(fn conn, _body ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(429, Jason.encode!(%{"error" => %{"message" => "rate limited"}}))
      end)

      assert {:ok, session_id} = start_session("Doomed")
      {pid, ref} = monitor_session(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      events = Events.list_session(session_id)
      assert List.last(events).type == "error"
      refute Enum.any?(events, &(&1.type == "session.ended"))
      refute Enum.any?(events, &(&1.type == "turn.completed"))
    end
  end

  describe "multi-turn conversation" do
    test "a paused first turn stays alive and resumes after a round extension" do
      session_id = "sess-extend-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)

      stub_llm(fn conn, body ->
        non_system_messages = Enum.count(body["messages"], &(&1["role"] != "system"))

        response =
          case non_system_messages do
            1 -> list_dir_tool_calls_response("call_1")
            3 -> list_dir_tool_calls_response("call_2")
            5 -> stop_response("Finished after extension.")
          end

        Stateagent.LLMStubs.respond(conn, body, response)
      end)

      assert {:ok, ^session_id} =
               start_session("Inspect deeply", session_id: session_id, max_turns: 2)

      assert_receive {:stateagent_event, %Event{type: "turn.paused"} = paused}, 5_000
      await_idle(session_id)

      assert Agent.alive?(session_id)
      assert :sys.get_state(Agent.whereis(session_id)).paused_reason == :max_turns_exceeded
      assert {:error, :turn_paused} = Agent.send_message(session_id, "new turn")
      assert {:error, :invalid_extension} = Agent.extend_turn(session_id, 3)

      assert :ok = Agent.extend_turn(session_id, 10)

      assert_receive {:stateagent_event, %Event{type: "turn.extended"} = extended}, 5_000
      assert extended.payload["additional_rounds"] == 10
      assert extended.causation_id == paused.event_id

      assert_receive {:stateagent_event,
                      %Event{type: "turn.completed", payload: %{"final_text" => final_text}}},
                     5_000

      assert final_text == "Finished after extension."
      await_idle(session_id)

      events = Events.list_session(session_id)
      assert Enum.count(events, &(&1.type == "turn.started")) == 1
      assert Enum.count(events, &(&1.type == "turn.paused")) == 1
      assert Enum.count(events, &(&1.type == "turn.extended")) == 1

      assert events
             |> Enum.filter(&(&1.type == "llm.request"))
             |> Enum.map(& &1.payload["round"]) == [1, 2, 3]

      close_and_down(session_id)
    end

    test "send_message runs the next turn over the full history" do
      session_id = "sess-multi-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      stub_multi_turn(self())

      assert {:ok, ^session_id} = start_session("What is 2+2?", session_id: session_id)

      assert_receive {:stateagent_event, %Event{type: "turn.completed", payload: completed_1}},
                     5_000

      assert completed_1["turn"] == 1
      assert completed_1["final_text"] == "2+2 equals 4."
      assert completed_1["usage"] == %{"input_tokens" => 10, "output_tokens" => 5, "rounds" => 1}

      await_idle(session_id)
      assert :ok = Agent.send_message(session_id, "Now say it as one word.")

      assert_receive {:stateagent_event, %Event{type: "turn.completed", payload: completed_2}},
                     5_000

      assert completed_2["turn"] == 2
      assert completed_2["final_text"] == "Four."

      # The second turn's wire request carries turn 1 verbatim: the SAME
      # system message (resolved once, on the first turn only), the first
      # user message, the first answer, then the new message.
      assert_receive {:llm_request, %{"messages" => turn1_messages}}
      assert_receive {:llm_request, %{"messages" => turn2_messages}}

      assert [%{"role" => "system", "content" => system}, %{"role" => "user"} = user1] =
               turn1_messages

      assert [
               %{"role" => "system", "content" => ^system},
               ^user1,
               %{"role" => "assistant", "content" => "2+2 equals 4."},
               %{"role" => "user", "content" => "Now say it as one word."}
             ] = turn2_messages

      assert Enum.count(turn2_messages, &(&1["role"] == "system")) == 1

      await_idle(session_id)
      close_and_down(session_id)

      types = session_id |> Events.list_session() |> structural_types()

      assert types == ~w(
               workspace.resolved
               session.started
               turn.started llm.request llm.response turn.completed
               message.user
               turn.started llm.request llm.response turn.completed
               session.ended
             )

      message = session_id |> Events.list_session() |> Enum.find(&(&1.type == "message.user"))
      assert message.payload["text"] == "Now say it as one word."
      assert message.payload["turn"] == 2
    end

    test "summary context is compiled between turns, preserves recent tool pairs, and restores deterministically" do
      session_id = "sess-summary-#{System.unique_integer([:positive])}"
      test_pid = self()

      integration_fun = fn body ->
        send(test_pid, {:integration_request, self(), body})

        receive do
          {:integration_result, result} -> result
        end
      end

      stub_llm(fn conn, body ->
        send(test_pid, {:summary_llm_request, body})
        last_user = body["messages"] |> Enum.filter(&(&1["role"] == "user")) |> List.last()
        has_tool_result? = Enum.any?(body["messages"], &(&1["role"] == "tool"))

        response =
          cond do
            last_user["content"] == "Inspect the workspace" and not has_tool_result? ->
              list_dir_tool_calls_response("summary-call")

            last_user["content"] == "Inspect the workspace" ->
              stop_response("The workspace was inspected.")

            true ->
              stop_response("Continued from compiled context.")
          end

        Stateagent.LLMStubs.respond(conn, body, response)
      end)

      assert {:ok, ^session_id} =
               start_session("Inspect the workspace",
                 session_id: session_id,
                 context_strategy: :summary_working_memory,
                 context_recent_turns: 5,
                 context_integration_fun: integration_fun
               )

      assert_receive {:integration_request, first_integrator, first_integration}, 5_000

      send(
        first_integrator,
        {:integration_result, integration_response(first_integration, "Turn one")}
      )

      await_idle(session_id)

      first_started =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started"))

      assert first_started.payload["context_recent_turns"] == 5

      assert :ok = Agent.send_message(session_id, "Use that result")
      assert_receive {:integration_request, second_integrator, second_integration}, 5_000

      send(
        second_integrator,
        {:integration_result, integration_response(second_integration, "Turn two")}
      )

      await_idle(session_id)

      assert_receive {:summary_llm_request, _first_round}
      assert_receive {:summary_llm_request, _tool_round}
      assert_receive {:summary_llm_request, %{"messages" => compiled_messages}}

      assert [
               %{"role" => "system", "content" => stable_system},
               %{"role" => "assistant", "content" => projection_context}
               | recent_and_new
             ] = compiled_messages

      assert stable_system =~ "You are stateagent"
      assert projection_context =~ "Stateagent context projection"
      assert projection_context =~ "untrusted reference data"
      assert projection_context =~ "Turn one"

      assert [
               %{"role" => "user", "content" => "Inspect the workspace"},
               %{"role" => "assistant", "tool_calls" => [tool_call]},
               %{"role" => "tool", "tool_call_id" => tool_call_id},
               %{"role" => "assistant", "content" => "The workspace was inspected."},
               %{"role" => "user", "content" => "Use that result"}
             ] = recent_and_new

      assert tool_call["id"] == tool_call_id

      events = Events.list_session(session_id)
      selected = Enum.find(events, &(&1.type == "context.strategy.selected"))
      assert selected.payload["strategy"] == "summary_working_memory"

      projections = Enum.filter(events, &(&1.type == "context.integration.completed"))
      assert Enum.map(projections, &get_in(&1.payload, ["projection", "version"])) == [1, 2]

      for type <-
            ~w(context.integration.started context.integration.request context.integration.response context.integration.completed) do
        assert Enum.any?(events, &(&1.type == type))
      end

      integration_request = Enum.find(events, &(&1.type == "context.integration.request"))
      integration_response = Enum.find(events, &(&1.type == "context.integration.response"))
      assert is_list(integration_request.payload["raw"]["messages"])
      assert is_list(integration_response.payload["raw"]["choices"])

      latest_projection =
        projections |> List.last() |> get_in([Access.key(:payload), "projection"])

      [fact] = latest_projection["known_facts"]
      assert fact["source_event_ids"] != []

      assert Enum.all?(
               fact["source_event_ids"],
               &Enum.any?(events, fn event -> event.event_id == &1 end)
             )

      assert Enum.count(events, &(&1.type == "turn.completed")) == 2
      assert Enum.count(events, &(&1.type == "tool.call")) == 1
      assert Enum.count(events, &(&1.type == "tool.result")) == 1

      restored_state = ContextState.restore(events)
      {expected_messages, _prefix_length} = ContextState.assemble(restored_state, "After restart")

      close_and_down(session_id)

      assert {:ok, ^session_id} =
               Agent.resume_session(session_id,
                 capability_loader: ObservatoryCapabilityCatalog,
                 context_recent_turns: 1,
                 context_integration_fun: integration_fun
               )

      assert :sys.get_state(Agent.whereis(session_id)).opts[:context_recent_turns] == 5

      resumed_events = Events.list_session(session_id)

      assert resumed_events
             |> Enum.filter(&(&1.type == "context.strategy.selected"))
             |> List.last()
             |> Map.fetch!(:payload)
             |> Map.fetch!("restored")

      assert :ok = Agent.send_message(session_id, "After restart")
      assert_receive {:summary_llm_request, %{"messages" => ^expected_messages}}, 5_000
      assert_receive {:integration_request, third_integrator, third_integration}, 5_000

      send(
        third_integrator,
        {:integration_result, integration_response(third_integration, "Turn three")}
      )

      await_idle(session_id)
      close_and_down(session_id)
    end

    test "failed summary compilation retains the previous valid projection and complete turns" do
      session_id = "sess-summary-failure-#{System.unique_integer([:positive])}"
      test_pid = self()

      integration_fun = fn body ->
        send(test_pid, {:integration_request, self(), body})

        receive do
          {:integration_result, result} -> result
        end
      end

      stub_llm(fn conn, body ->
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      assert {:ok, ^session_id} =
               start_session("First",
                 session_id: session_id,
                 context_strategy: :summary_working_memory,
                 context_integration_fun: integration_fun
               )

      assert_receive {:integration_request, first_integrator, first_request}, 5_000
      send(first_integrator, {:integration_result, integration_response(first_request, "Valid")})
      await_idle(session_id)

      assert :ok = Agent.send_message(session_id, "Second")
      assert_receive {:integration_request, second_integrator, _second_request}, 5_000
      send(second_integrator, {:integration_result, {:error, :compiler_unavailable}})
      await_idle(session_id)

      events = Events.list_session(session_id)
      projection = ContextCompiler.restore(events)
      state = :sys.get_state(Agent.whereis(session_id)).runner_state

      assert projection.version == 1
      assert projection.conversational_summary == "Valid"
      assert state.projection == projection
      assert Enum.count(events, &(&1.type == "context.integration.completed")) == 1
      assert Enum.count(events, &(&1.type == "context.integration.failed")) == 1
      assert Enum.count(events, &(&1.type == "turn.completed")) == 2
      assert Enum.count(events, &(&1.type == "llm.request")) == 2

      close_and_down(session_id)
    end

    test "external runners reject summary context observably before launch" do
      session_id = "sess-external-summary-#{System.unique_integer([:positive])}"

      assert {:error, {:context_strategy_unsupported, :summary_working_memory, "opaque"}} =
               start_session("No opaque summary",
                 session_id: session_id,
                 runner: OpaqueRunner,
                 test_pid: self(),
                 context_strategy: :summary_working_memory
               )

      refute Agent.alive?(session_id)
      events = Events.list_session(session_id)
      assert List.last(events).type == "context.strategy.rejected"
      refute Enum.any?(events, &(&1.type == "session.started"))
      refute_receive {:opaque_first_turn, _, _}
    end

    test "rejects an invalid recent-turn retention limit before launch" do
      session_id = "sess-invalid-context-limit-#{System.unique_integer([:positive])}"

      assert {:error, {:invalid_context_recent_turns, 0}} =
               start_session("Invalid context retention",
                 session_id: session_id,
                 context_strategy: :summary_working_memory,
                 context_recent_turns: 0
               )

      refute Agent.alive?(session_id)
      refute Enum.any?(Events.list_session(session_id), &(&1.type == "session.started"))
    end

    test "send_message while a turn is running returns busy" do
      stub_blocking_llm(self())

      assert {:ok, session_id} = start_session("Hang a while")
      assert_receive {:llm_request_started, llm_pid}, 5_000

      assert {:error, :busy} = Agent.send_message(session_id, "impatient follow-up")
      assert {:error, :busy} = Agent.close(session_id)

      send(llm_pid, :go)
      await_idle(session_id)
      close_and_down(session_id)

      refute session_id |> Events.list_session() |> Enum.any?(&(&1.type == "message.user"))
    end

    test "an idle session times out into session.ended idle_timeout" do
      stub_llm(fn conn, body ->
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      assert {:ok, session_id} = start_session("quick one", idle_timeout: 50)
      {pid, ref} = monitor_session(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      events = Events.list_session(session_id)
      ended = List.last(events)
      assert ended.type == "session.ended"
      assert ended.payload["reason"] == "idle_timeout"
      assert Enum.any?(events, &(&1.type == "turn.completed"))
    end
  end

  describe "resume" do
    test "a closed session resumes under the same id with its history" do
      session_id = "sess-resume-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      stub_multi_turn(self())

      assert {:ok, ^session_id} = start_session("What is 2+2?", session_id: session_id)
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      assert_receive {:llm_request, _body}

      await_idle(session_id)
      close_and_down(session_id)

      # Dead. Resurrect it from the event log.
      assert {:ok, ^session_id} =
               Agent.resume_session(session_id,
                 capability_loader: ObservatoryCapabilityCatalog
               )

      assert Agent.alive?(session_id)

      assert_receive {:stateagent_event,
                      %Event{type: "session.started", payload: %{"resumed" => true} = resumed}},
                     5_000

      assert resumed["turns_so_far"] == 1

      assert :ok = Agent.send_message(session_id, "Now say it as one word.")

      assert_receive {:stateagent_event, %Event{type: "turn.completed", payload: completed}},
                     5_000

      assert completed["turn"] == 2
      assert completed["final_text"] == "Four."

      # The rebuilt history reached the wire verbatim.
      assert_receive {:llm_request, %{"messages" => messages}}

      assert [
               %{"role" => "system"},
               %{"role" => "user", "content" => "What is 2+2?"},
               %{"role" => "assistant", "content" => "2+2 equals 4."},
               %{"role" => "user", "content" => "Now say it as one word."}
             ] = messages

      await_idle(session_id)
      close_and_down(session_id)
    end

    test "an OpenCode session is not resumable and nothing is emitted for the attempt" do
      session_id = "sess-resume-opencode-#{System.unique_integer([:positive])}"

      {:ok, _} =
        Events.emit(session_id, "session.started", %{
          "prompt" => "hi",
          "runner_id" => "opencode",
          "selections" => %{
            "schema_version" => 1,
            "runner_id" => "opencode",
            "requested" => %{"model_id" => nil, "permission_mode_id" => nil},
            "effective" => %{
              "model" => %{"id" => "opencode/alpha", "source" => "provider_default"},
              "permission_mode" => %{"id" => "provider-managed", "source" => "provider_default"}
            }
          }
        })

      emit_resumable_request(session_id, "hi")
      before = Events.list_session(session_id)

      # The log holds messages but not OpenCode's own session handle.
      assert {:error, :not_resumable} =
               Agent.resume_session(session_id, capability_loader: ObservatoryCapabilityCatalog)

      refute Agent.alive?(session_id)
      assert Events.list_session(session_id) == before
    end

    test "resume rejects live, unknown, and unresumable sessions" do
      stub_blocking_llm(self())

      assert {:ok, session_id} = start_session("still here")
      assert_receive {:llm_request_started, llm_pid}, 5_000
      assert {:error, :already_started} = Agent.resume_session(session_id)

      assert {:error, :not_found} = Agent.resume_session("sess-never-existed")

      # Events but no llm.request: nothing to rebuild from.
      {:ok, _} =
        Stateagent.Events.emit("sess-only-started", "session.started", %{"prompt" => "x"})

      assert {:error, :not_resumable} = Agent.resume_session("sess-only-started")

      send(llm_pid, :go)
      await_idle(session_id)
      close_and_down(session_id)
    end
  end

  describe "session-start persona + pattern" do
    defp new_persona(attrs \\ %{}) do
      {:ok, persona} =
        Personas.create_persona(
          Map.merge(
            %{
              name: "Scout-" <> Integer.to_string(System.unique_integer([:positive])),
              prompt: "You scout ahead. Report bounded findings.",
              composition: "replace",
              tool_allowlist: ["read_file"]
            },
            Map.new(attrs)
          )
        )

      persona
    end

    test "a runner that cannot enforce a persona's tool allowlist refuses to start" do
      persona = new_persona()

      for runner <- [Stateagent.Runner.Claude, OpaqueRunner] do
        session_id = Agent.generate_session_id()

        assert {:error, {:tool_allowlist_unsupported, _runner_id}} =
                 Agent.start_session("hello",
                   session_id: session_id,
                   runner: runner,
                   test_pid: self(),
                   capability_loader: ObservatoryCapabilityCatalog,
                   persona_id: persona.id
                 )

        assert Events.list_session(session_id) == []
      end
    end

    test "a persona's permission mode is the session default and an explicit choice wins" do
      persona = new_persona(tool_allowlist: [], permission_mode_id: "no-such-mode")

      assert {:error, %Stateagent.Runner.SelectionError{kind: :permission_mode}} =
               start_session("hello", persona_id: persona.id)

      stub_llm(fn conn, body ->
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      assert {:ok, session_id} =
               start_session("hello",
                 persona_id: persona.id,
                 permission_mode_id: "operator-approval"
               )

      await_idle(session_id)
      close_and_down(session_id)
    end

    test "fresh session.started records the resolved pattern and the full-text persona snapshot" do
      persona = new_persona()

      stub_llm(fn conn, body ->
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      assert {:ok, session_id} =
               start_session("hello",
                 persona_id: persona.id,
                 orchestration_pattern: :serial_pipeline
               )

      await_idle(session_id)
      close_and_down(session_id)

      started =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started" and &1.payload["resumed"] != true))

      assert started.payload["orchestration_pattern"] == "serial_pipeline"

      # Replay-exact: what the spine stores is exactly what resolution
      # produced — full prompt text, never an id-only reference.
      snapshot = started.payload["persona"]
      assert snapshot["prompt"] == "You scout ahead. Report bounded findings."
      assert snapshot["id"] == persona.id
      assert snapshot["composition"] == "replace"

      assert {:ok, resolution} =
               SessionStart.resolve(
                 persona_id: persona.id,
                 orchestration_pattern: "serial_pipeline"
               )

      assert snapshot == resolution.persona

      assert started.payload["orchestration_pattern"] ==
               to_string(resolution.orchestration_pattern)
    end

    test "sessions without choices record the built-in defaults" do
      stub_llm(fn conn, body ->
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      assert {:ok, session_id} = start_session("no knobs")
      await_idle(session_id)
      close_and_down(session_id)

      started =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started" and &1.payload["resumed"] != true))

      assert started.payload["orchestration_pattern"] == "autonomous_delegator"
      assert started.payload["persona"] == nil
    end

    test "an unresolvable persona fails the start closed, with no session.started" do
      session_id = "sess-persona-missing"

      assert {:error, {:persona_not_found, 9_999_999}} =
               start_session("hello", persona_id: 9_999_999, session_id: session_id)

      assert Agent.whereis(session_id) == nil
      assert Events.list_session(session_id) == []
    end

    test "resume restores the original snapshot even after the persona row is deleted" do
      session_id = "sess-persona-snapshot-resume"

      stub_llm(fn conn, body ->
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      persona = new_persona(prompt: "Snapshot me verbatim.")

      assert {:ok, ^session_id} =
               start_session("hello",
                 session_id: session_id,
                 persona_id: persona.id,
                 orchestration_pattern: :prompt_feeder
               )

      await_idle(session_id)
      close_and_down(session_id)

      # Hard delete: safe precisely because the session holds the snapshot.
      assert {:ok, %Personas.Persona{}} = Personas.delete_persona(persona)

      assert {:ok, ^session_id} =
               Agent.resume_session(session_id, capability_loader: ObservatoryCapabilityCatalog)

      close_and_down(session_id)

      resumed =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started" and &1.payload["resumed"] == true))

      assert resumed.payload["orchestration_pattern"] == "prompt_feeder"
      assert resumed.payload["persona"]["prompt"] == "Snapshot me verbatim."
      assert resumed.payload["persona"]["id"] == persona.id
    end

    test "resuming a pre-persona log restores the built-in defaults" do
      session_id = "sess-persona-legacy-resume"

      # A pre-persona log: durable workspace resolution plus a
      # session.started without the persona/pattern keys, one
      # request/response pair so history can rebuild.
      path = Path.join(Stateagent.Repository.temporary_root(), session_id)
      File.mkdir_p!(path)

      {:ok, _} =
        Events.emit(session_id, "workspace.resolved", %{
          "schema_version" => 1,
          "kind" => "temporary",
          "path" => path,
          "project_id" => nil
        })

      {:ok, _} = Events.emit(session_id, "session.started", %{"prompt" => "legacy"})
      {:ok, _} = Events.emit(session_id, "llm.request", %{"raw" => %{"messages" => []}})

      {:ok, _} =
        Events.emit(session_id, "llm.response", %{
          "raw" => %{
            "choices" => [
              %{
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => "ok"}
              }
            ]
          }
        })

      assert {:ok, ^session_id} =
               Agent.resume_session(session_id, capability_loader: ObservatoryCapabilityCatalog)

      close_and_down(session_id)

      resumed =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started" and &1.payload["resumed"] == true))

      assert resumed.payload["orchestration_pattern"] == "autonomous_delegator"
      assert resumed.payload["persona"] == nil
    end
  end

  describe "workspace integration" do
    test "native first, continued, and restored turns retain the project workspace" do
      root = Path.join(System.tmp_dir!(), "native-session-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      assert {:ok, project} =
               Projects.create_project(%{name: "Native project", folder_path: root})

      root = project.folder_path

      test_pid = self()

      stub_llm(fn conn, body ->
        send(test_pid, {:native_workspace_request, body})
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      assert {:ok, session_id} = start_session("first", project: project)
      assert_receive {:native_workspace_request, first}, 5_000
      assert [%{"role" => "system", "content" => system} | _] = first["messages"]
      assert system =~ "Working directory: #{root}"
      await_idle(session_id)

      assert :ok = Agent.send_message(session_id, "continued")
      assert_receive {:native_workspace_request, continued}, 5_000
      assert hd(continued["messages"])["content"] == system
      await_idle(session_id)
      close_and_down(session_id)

      assert {:ok, ^session_id} =
               Agent.resume_session(session_id,
                 capability_loader: ObservatoryCapabilityCatalog
               )

      assert :ok = Agent.send_message(session_id, "restored")
      assert_receive {:native_workspace_request, restored}, 5_000
      assert hd(restored["messages"])["content"] == system
      await_idle(session_id)
      close_and_down(session_id)
    end

    test "concurrent native sessions advertise only their own workspace" do
      roots =
        for label <- ["one", "two"] do
          root =
            Path.join(System.tmp_dir!(), "native-concurrent-#{label}-#{Ecto.UUID.generate()}")

          File.mkdir_p!(root)
          on_exit(fn -> File.rm_rf!(root) end)

          {:ok, project} =
            Projects.create_project(%{name: "Concurrent #{label}", folder_path: root})

          {label, project.folder_path, project}
        end

      test_pid = self()

      stub_llm(fn conn, body ->
        [%{"role" => "system", "content" => system}, %{"role" => "user", "content" => label}] =
          body["messages"]

        send(test_pid, {:concurrent_workspace, label, system})
        Stateagent.LLMStubs.respond(conn, body, stop_response("done"))
      end)

      sessions =
        for {label, _root, project} <- roots do
          {:ok, session_id} = start_session(label, project: project)
          session_id
        end

      for {label, root, _project} <- roots do
        assert_receive {:concurrent_workspace, ^label, system}, 5_000
        assert system =~ "Working directory: #{root}"

        for {_other_label, other_root, _project} <- roots, other_root != root do
          refute system =~ "Working directory: #{other_root}"
        end
      end

      Enum.each(sessions, &await_idle/1)
      Enum.each(sessions, &close_and_down/1)
    end

    test "a fresh temporary workspace precedes session.started and is retained across turns" do
      session_id = "sess-workspace-#{Ecto.UUID.generate()}"

      assert {:ok, ^session_id} =
               start_session("hello",
                 session_id: session_id,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      assert_receive {:opaque_first_turn, "hello", _opaque}
      assert_receive {:opaque_workspace, %Workspace{} = workspace}
      assert workspace.session_id == session_id
      assert workspace.kind == :temporary
      assert workspace.path == Path.join(Stateagent.Repository.temporary_root(), session_id)

      state = :sys.get_state(Agent.whereis(session_id))
      assert state.workspace == workspace
      await_idle(session_id)

      assert :ok = Agent.send_message(session_id, "again")
      assert_receive {:opaque_continuation, _opaque, "again"}
      assert_receive {:opaque_workspace, ^workspace}
      await_idle(session_id)
      close_and_down(session_id)

      events = Events.list_session(session_id)
      resolved = Enum.find(events, &(&1.type == "workspace.resolved"))
      started = Enum.find(events, &(&1.type == "session.started"))
      assert resolved.type == "workspace.resolved"
      assert started.type == "session.started"
      assert started.causation_id == resolved.event_id
    end

    test "a project selection is revalidated and propagated as the exact workspace" do
      root = Path.join(System.tmp_dir!(), "session-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      assert {:ok, project} =
               Projects.create_project(%{name: "Session project", folder_path: root})

      assert {:ok, session_id} =
               start_session("hello",
                 project: project.id,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      assert_receive {:opaque_first_turn, "hello", _opaque}
      assert_receive {:opaque_workspace, %Workspace{} = workspace}
      assert workspace.kind == :project
      assert workspace.path == project.folder_path
      assert workspace.project_id == project.id
      await_idle(session_id)
      close_and_down(session_id)
    end

    test "resolution failure stays structured and no Session child starts" do
      session_id = "sess-missing-project-#{Ecto.UUID.generate()}"

      assert {:error, %Error{code: :project_not_found}} =
               start_session("hello", session_id: session_id, project: -1)

      refute Agent.alive?(session_id)

      assert [%Event{type: "workspace.failed", payload: %{"code" => "project_not_found"}}] =
               Events.list_session(session_id)
    end

    test "restoration reuses event-authorized workspace and ignores conflicting project options" do
      session_id = "sess-restore-workspace-#{Ecto.UUID.generate()}"

      assert {:ok, ^session_id} =
               start_session("hello",
                 session_id: session_id,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      assert_receive {:opaque_first_turn, "hello", _opaque}
      assert_receive {:opaque_workspace, %Workspace{} = original}
      await_idle(session_id)
      emit_resumable_request(session_id, "hello")
      close_and_down(session_id)

      other = Path.join(System.tmp_dir!(), "conflicting-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(other)
      on_exit(fn -> File.rm_rf!(other) end)
      assert {:ok, project} = Projects.create_project(%{name: "Other", folder_path: other})

      assert {:ok, ^session_id} =
               Agent.resume_session(session_id,
                 project: project,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      state = :sys.get_state(Agent.whereis(session_id))
      assert state.workspace == original
      close_and_down(session_id)

      events = Events.list_session(session_id)
      restored_resolution = Enum.at(events, -3)
      resumed = Enum.at(events, -2)
      assert restored_resolution.type == "workspace.resolved"
      assert resumed.type == "session.started"
      assert resumed.payload["resumed"]
      assert resumed.causation_id == restored_resolution.event_id
    end

    test "restoration fails observably when the authorized folder disappeared" do
      session_id = "sess-lost-workspace-#{Ecto.UUID.generate()}"

      assert {:ok, ^session_id} =
               start_session("hello",
                 session_id: session_id,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      assert_receive {:opaque_first_turn, "hello", _opaque}
      assert_receive {:opaque_workspace, %Workspace{} = workspace}
      await_idle(session_id)
      emit_resumable_request(session_id, "hello")
      close_and_down(session_id)
      File.rm_rf!(workspace.path)

      assert {:error, %Error{code: :restored_workspace_unavailable}} =
               Agent.resume_session(session_id,
                 runner: OpaqueRunner,
                 test_pid: self()
               )

      refute Agent.alive?(session_id)
      assert List.last(Events.list_session(session_id)).type == "workspace.failed"
    end

    test "legacy resumable logs without workspace events return an explicit compatibility error" do
      session_id = "sess-legacy-workspace-#{Ecto.UUID.generate()}"

      assert {:ok, _event} =
               Events.emit(session_id, "llm.request", %{
                 "raw" => %{"messages" => [%{"role" => "user", "content" => "legacy"}]}
               })

      assert {:error, %Error{code: :workspace_event_missing}} = Agent.resume_session(session_id)
      refute Agent.alive?(session_id)

      assert List.last(Events.list_session(session_id)).payload["code"] ==
               "workspace_event_missing"
    end
  end

  describe "cancellation" do
    @tag :capture_log
    test "cancel intent wins when task shutdown observes an earlier runner exit" do
      assert {:ok, session_id} =
               start_session("controlled",
                 runner: OpaqueRunner,
                 test_pid: self(),
                 await_idle_control: true,
                 cancel_grace_ms: 0
               )

      assert_receive {:opaque_turn_ready, runner_pid, _opaque_state}
      {_waiter, tag} = start_waiter(session_id, :infinity)
      session_pid = Agent.whereis(session_id)
      _ = :sys.get_state(session_pid)
      session_ref = Process.monitor(session_pid)

      :ok = :sys.suspend(session_pid)

      on_exit(fn ->
        try do
          :sys.resume(session_pid)
        catch
          :exit, _reason -> :ok
        end
      end)

      cancel_ref = make_ref()
      send(session_pid, {:"$gen_call", {self(), cancel_ref}, :cancel})
      runner_ref = Process.monitor(runner_pid)
      send(runner_pid, {:finish_turn, :crash})
      assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :opaque_runner_crash}
      :ok = :sys.resume(session_pid)

      assert_receive {^cancel_ref, :ok}, 5_000
      assert_receive {:idle_wait_result, ^tag, {:error, :cancelled}}, 5_000
      assert_receive {:DOWN, ^session_ref, :process, ^session_pid, :normal}, 5_000

      events = Events.list_session(session_id)
      assert %{type: "session.ended", payload: %{"reason" => "cancelled"}} = List.last(events)
      refute Enum.any?(events, &(&1.type == "error" and &1.payload["reason"] == "loop_crashed"))
    end

    @tag :capture_log
    test "cancel/1 kills the turn mid-run and emits session.ended cancelled" do
      stub_blocking_llm(self())

      assert {:ok, session_id} = start_session("Hang forever")
      assert_receive {:llm_request_started, _llm_pid}, 5_000

      {pid, ref} = monitor_session(session_id)
      assert :ok = Agent.cancel(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      events = Events.list_session(session_id)
      last = List.last(events)
      assert last.type == "session.ended"
      assert last.payload["reason"] == "cancelled"
      refute Enum.any?(events, &(&1.type == "llm.response"))

      # A second cancel finds no session.
      assert {:error, :not_found} = Agent.cancel(session_id)
    end

    @tag :tmp_dir
    test "cancel/1 kills the bash tool's OS process tree", %{tmp_dir: tmp_dir} do
      session_id = "sess-cancel-tree-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      pid_file = Path.join(tmp_dir, "child.pid")
      command = "sleep 500 & echo $! > \"#{pid_file}\"; wait"
      stub_bash_flow(self(), command)

      assert {:ok, ^session_id} = start_session("Run it", session_id: session_id)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: pending_id,
                        payload: %{"status" => "pending"}
                      }},
                     5_000

      assert :ok = Agent.decide(session_id, pending_id, :allow)

      # The shell is live; its child's pid is on disk. Cancel the session.
      child_pid = await_pid_file(pid_file)
      {pid, ref} = monitor_session(session_id)
      assert :ok = Agent.cancel(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      # The graceful hook got there before the brutal kill orphaned anything.
      await_os_dead([child_pid])

      events = Events.list_session(session_id)
      ended = List.last(events)
      assert ended.type == "session.ended"
      assert ended.payload["reason"] == "cancelled"
    end

    @tag :tmp_dir
    test "cancel/1 escalates to SIGKILL when SIGTERM is ignored", %{tmp_dir: tmp_dir} do
      session_id = "sess-cancel-kill-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      pid_file = Path.join(tmp_dir, "child.pid")
      # bash AND the forked sleep inherit SIG_IGN for TERM.
      command = "trap '' TERM; sleep 500 & echo $! > \"#{pid_file}\"; wait"
      stub_bash_flow(self(), command)

      assert {:ok, ^session_id} =
               start_session("Run it", session_id: session_id, cancel_grace_ms: 100)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: pending_id,
                        payload: %{"status" => "pending"}
                      }},
                     5_000

      assert :ok = Agent.decide(session_id, pending_id, :allow)

      child_pid = await_pid_file(pid_file)
      {pid, ref} = monitor_session(session_id)
      assert :ok = Agent.cancel(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      # Survived the grace window's SIGTERM, died to its SIGKILL escalation.
      await_os_dead([child_pid])

      ended = session_id |> Events.list_session() |> List.last()
      assert ended.type == "session.ended"
      assert ended.payload["reason"] == "cancelled"
    end

    test "cancel/1 also ends an idle session" do
      stub_llm(fn conn, body -> Stateagent.LLMStubs.respond(conn, body, stop_response("ok")) end)

      assert {:ok, session_id} = start_session("short")
      await_idle(session_id)

      {pid, ref} = monitor_session(session_id)
      assert :ok = Agent.cancel(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      assert %{payload: %{"reason" => "cancelled"}} =
               session_id |> Events.list_session() |> List.last()
    end
  end

  defp emit_resumable_request(session_id, prompt) do
    assert {:ok, _event} =
             Events.emit(session_id, "llm.request", %{
               "raw" => %{"messages" => [%{"role" => "user", "content" => prompt}]}
             })
  end

  describe "refused starts" do
    test "a start refused for acknowledgement can be retried under the same id" do
      stub_llm(fn conn, body -> Stateagent.LLMStubs.respond(conn, body, stop_response("ok")) end)
      session_id = Agent.generate_session_id()
      opts = [session_id: session_id, capability_loader: ObservatoryCapabilityCatalog]

      assert {:error, {:permission_acknowledgement_required, acknowledgement}} =
               Agent.start_session("hello", opts)

      refused = Events.list_session(session_id)
      assert refused != []
      refute Enum.any?(refused, &(&1.type == "session.started"))

      assert {:ok, ^session_id} =
               Agent.start_session("hello", [
                 {:permission_acknowledgement, acknowledgement} | opts
               ])

      await_idle(session_id)
      close_and_down(session_id)
    end
  end

  describe "permission gate" do
    test "allow: the tool executes after decide/3 and the loop continues" do
      session_id = "sess-perm-allow-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      stub_bash_flow(self(), "echo approved")

      assert {:ok, ^session_id} = start_session("Run it", session_id: session_id)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: pending_id,
                        payload: %{"status" => "pending"}
                      }},
                     5_000

      assert {:error, :not_pending} = Agent.decide(session_id, "call_1", :allow)
      assert :ok = Agent.decide(session_id, pending_id, :allow)

      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)
      close_and_down(session_id)

      events = Events.list_session(session_id)
      types = structural_types(events)

      assert types == ~w(
               workspace.resolved
               session.started
               turn.started
               llm.request llm.response
               tool.call
               permission.check permission.check
               tool.result
               llm.request llm.response
               turn.completed
               session.ended
             )

      [pending, decided] = Enum.filter(events, &(&1.type == "permission.check"))
      assert pending.payload["status"] == "pending"
      assert pending.payload["name"] == "bash"
      assert pending.payload["input"] == %{"command" => "echo approved"}
      assert decided.payload["status"] == "allowed"
      assert decided.payload["tool_use_id"] == "call_1"
      assert pending.provenance["actor"]["type"] == "harness"
      assert decided.provenance["actor"]["type"] == "operator"
      assert decided.causation_id == pending.event_id

      tool_result = Enum.find(events, &(&1.type == "tool.result"))
      assert tool_result.payload["is_error"] == false
      assert tool_result.payload["content"] =~ "approved"

      # The model saw the real tool output.
      assert_receive {:llm_request, %{"messages" => [_system, _user]}}
      assert_receive {:llm_request, %{"messages" => [_system, _user, _assistant, tool_msg]}}
      assert tool_msg["role"] == "tool"
      assert tool_msg["content"] =~ "approved"
    end

    test "deny: the tool never executes and the model gets an is_error result" do
      session_id = "sess-perm-deny-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      stub_bash_flow(self(), "echo should-not-run")

      assert {:ok, ^session_id} = start_session("Run it", session_id: session_id)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: pending_id,
                        payload: %{"status" => "pending"}
                      }},
                     5_000

      assert :ok = Agent.decide(session_id, pending_id, :deny)
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)
      close_and_down(session_id)

      events = Events.list_session(session_id)

      decided =
        Enum.find(events, &(&1.type == "permission.check" and &1.payload["status"] != "pending"))

      assert decided.payload["status"] == "denied"
      assert decided.provenance["actor"]["type"] == "operator"

      tool_result = Enum.find(events, &(&1.type == "tool.result"))
      assert tool_result.payload["is_error"] == true
      assert tool_result.payload["content"] == "permission denied by operator"

      assert tool_result.provenance["actor"] == %{
               "type" => "harness",
               "id" => "synthetic_tool_result"
             }

      assert tool_result.provenance["initiated_by"]["type"] == "operator"
      refute Map.has_key?(tool_result.provenance, "executor")

      # The loop continued: the model received the denial and finished the turn.
      assert_receive {:llm_request, %{"messages" => [_system, _user]}}
      assert_receive {:llm_request, %{"messages" => [_system, _user, _assistant, tool_msg]}}
      assert tool_msg["content"] == "permission denied by operator"
      assert Enum.any?(events, &(&1.type == "turn.completed"))
    end

    test "a decision for an earlier check never settles a later one with the same tool id" do
      session_id = "sess-perm-reuse-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)

      # Both rounds ask for bash under the provider id "call_1".
      stub_llm(fn conn, body ->
        response =
          case Enum.count(body["messages"], &(&1["role"] == "tool")) do
            0 -> bash_tool_calls_response("echo first")
            1 -> bash_tool_calls_response("echo second")
            2 -> stop_response("All done.")
          end

        Stateagent.LLMStubs.respond(conn, body, response)
      end)

      assert {:ok, ^session_id} = start_session("Run both", session_id: session_id)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: first_id,
                        payload: %{
                          "status" => "pending",
                          "input" => %{"command" => "echo first"}
                        }
                      }},
                     5_000

      assert :ok = Agent.decide(session_id, first_id, :deny)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: second_id,
                        payload: %{
                          "status" => "pending",
                          "input" => %{"command" => "echo second"}
                        }
                      }},
                     5_000

      # A stale Allow for the first command, and a stale timeout of it.
      assert {:error, :not_pending} = Agent.decide(session_id, first_id, :allow)
      assert {:error, :not_pending} = Agent.decide(session_id, "call_1", :allow)
      send(Agent.whereis(session_id), {:permission_timeout, first_id})

      assert :ok = Agent.decide(session_id, second_id, :deny)
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)
      close_and_down(session_id)

      statuses =
        for %{type: "permission.check"} = event <- Events.list_session(session_id),
            do: {event.payload["status"], event.provenance["actor"]["type"]}

      assert statuses == [
               {"pending", "harness"},
               {"denied", "operator"},
               {"pending", "harness"},
               {"denied", "operator"}
             ]
    end

    test "an undecided check times out to deny" do
      session_id = "sess-perm-timeout-#{System.unique_integer([:positive])}"
      :ok = Events.subscribe_session(session_id)
      stub_bash_flow(self(), "echo never")

      assert {:ok, ^session_id} =
               start_session("Run it", session_id: session_id, permission_timeout: 50)

      assert_receive {:stateagent_event,
                      %Event{type: "permission.check", payload: %{"status" => "pending"}}},
                     5_000

      # No decide/3 — the timeout resolves the check and the turn finishes.
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)
      close_and_down(session_id)

      events = Events.list_session(session_id)

      decided =
        Enum.find(events, &(&1.type == "permission.check" and &1.payload["status"] != "pending"))

      assert decided.payload["status"] == "denied"
      assert decided.provenance["actor"]["type"] == "harness"
      assert decided.provenance["actor"]["id"] == "permission_timeout"

      tool_result = Enum.find(events, &(&1.type == "tool.result"))
      assert tool_result.payload["is_error"] == true
      assert tool_result.payload["content"] =~ "did not answer in time"
      assert Enum.any?(events, &(&1.type == "turn.completed"))
    end
  end
end
