defmodule Stateagent.Agent.LoopTest do
  use Stateagent.DataCase, async: false

  import Stateagent.Test.OSHelpers

  alias Stateagent.Agent.Loop
  alias Stateagent.Agent.LoopContinuation
  alias Stateagent.Agent.SystemPrompt
  alias Stateagent.Events
  alias Stateagent.Events.Sessions
  alias Stateagent.Runner.Native.ContextState
  alias Stateagent.Workspaces.Workspace

  @session_id "sess-loop-test"
  @model "accounts/fireworks/models/kimi-k3"

  # Not the system temp folder itself: that can hold so many entries that a
  # listing of it exceeds the stub server's request limit.
  setup do
    File.mkdir!(workspace_dir())
    on_exit(fn -> File.rm_rf!(workspace_dir()) end)
  end

  defp workspace_dir, do: Path.join(System.tmp_dir!(), "stateagent-loop-test-#{System.pid()}")

  # Standalone loop calls deliberately receive a resolved workspace fixture;
  # production calls get the exact struct from Agent.Session.
  defp run(prompt, opts) do
    Loop.run(prompt, Keyword.put_new(opts, :workspace, workspace()))
  end

  defp run_approved(prompt) do
    run(prompt, session_id: @session_id, on_permission: fn _request -> :allow end)
  end

  defp run_turn(messages, opts) do
    Loop.run_turn(messages, Keyword.put_new(opts, :workspace, workspace()))
  end

  defp workspace(path \\ workspace_dir()) do
    %Workspace{session_id: @session_id, kind: :temporary, path: path}
  end

  defp stub_llm(fun) do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      fun.(conn, Jason.decode!(raw))
    end)
  end

  # Pins the retry backoff to zero so retry tests stay fast and
  # deterministic; restores the knob on test exit.
  defp pin_retry_delay do
    Application.put_env(:stateagent, :llm_retry_delay_ms, 0)
    on_exit(fn -> Application.delete_env(:stateagent, :llm_retry_delay_ms) end)
  end

  # llm.token events (one per streamed delta chunk) interleave between
  # llm.request and llm.response; ordering assertions target the
  # structural skeleton. Token behavior itself has dedicated tests below.
  defp structural_types(events) do
    events |> Enum.reject(&(&1.type == "llm.token")) |> Enum.map(& &1.type)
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

  defp tool_calls_response(tool_name, arguments_json, id \\ "call_1") do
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
            "content" => "Let me check.",
            "tool_calls" => [
              %{
                "id" => id,
                "type" => "function",
                "function" => %{"name" => tool_name, "arguments" => arguments_json}
              }
            ]
          }
        }
      ],
      "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 15, "total_tokens" => 25}
    }
  end

  test "terminates on finish_reason stop and emits the turn event sequence" do
    stub_llm(fn conn, body ->
      Stateagent.LLMStubs.respond(conn, body, stop_response("Hello there."))
    end)

    assert {:ok, result} = run("Say hello", session_id: @session_id)
    assert result.session_id == @session_id
    assert result.final_text == "Hello there."
    assert result.stop_reason == "stop"
    assert result.turn == 1

    assert [%{"role" => "system"}, %{"role" => "user"}, %{"role" => "assistant"}] =
             result.messages

    events = Events.list_session(@session_id)
    types = structural_types(events)
    assert types == ~w(session.started turn.started llm.request llm.response turn.completed)

    # The loop closes the TURN, not the session — lifecycle is the
    # Session's job, so a standalone run leaves the log idle.
    completed = Enum.find(events, &(&1.type == "turn.completed"))
    assert completed.payload["turn"] == 1
    assert completed.payload["stop_reason"] == "stop"
    assert completed.payload["final_text"] == "Hello there."

    assert completed.payload["usage"] == %{
             "input_tokens" => 10,
             "output_tokens" => 5,
             "rounds" => 1
           }

    [started, turn_started, request, response, completed] =
      Enum.reject(events, &(&1.type == "llm.token"))

    assert turn_started.causation_id == started.event_id
    assert request.causation_id == turn_started.event_id
    assert response.causation_id == request.event_id
    assert completed.causation_id == response.event_id
    assert Enum.uniq(Enum.map(events, & &1.correlation_id)) == [started.correlation_id]
    assert Enum.all?(events, &(&1.provenance["schema_version"] == 1))
    assert request.provenance["actor"]["type"] == "runner"
    assert response.provenance["actor"]["type"] == "agent"
  end

  test "the persona snapshot rides the resolved system message on the spine" do
    stub_llm(fn conn, body ->
      Stateagent.LLMStubs.respond(conn, body, stop_response("Layered."))
    end)

    assert {:ok, result} =
             run("Say hello",
               session_id: @session_id,
               persona_snapshot: %{
                 "schema_version" => 1,
                 "id" => "p1",
                 "name" => "Scout",
                 "description" => nil,
                 "prompt" => "You scout ahead.",
                 "composition" => "layer",
                 "tool_allowlist" => [],
                 "permission_mode_id" => nil
               }
             )

    assert result.final_text == "Layered."

    request = Events.list_session(@session_id) |> Enum.find(&(&1.type == "llm.request"))

    assert [%{"role" => "system", "content" => system}, %{"role" => "user"}] =
             request.payload["raw"]["messages"]

    assert String.starts_with?(system, SystemPrompt.identity())
    assert String.ends_with?(system, "\n\nYou scout ahead.")
  end

  test "tool affordances and configured changes are recorded verbatim on the event spine" do
    test_pid = self()
    previous = Application.get_env(:stateagent, :extra_tools, [])
    on_exit(fn -> Application.put_env(:stateagent, :extra_tools, previous) end)
    Application.put_env(:stateagent, :extra_tools, [])

    stub_llm(fn conn, body ->
      send(test_pid, {:advertised_tools, body["tools"]})
      Stateagent.LLMStubs.respond(conn, body, stop_response("Done."))
    end)

    assert {:ok, first} = run("Hello", session_id: @session_id)
    assert_receive {:advertised_tools, initial_tools}

    assert Enum.map(initial_tools, & &1["function"]["name"]) ==
             ~w(read_file list_dir session_history checkpoint bash delegate delegation_decide delegation_status delegation_cancel delegation_result)

    Application.put_env(:stateagent, :extra_tools, [
      Stateagent.Agent.LoopTest.ContextProbeTool
    ])

    history = first.messages ++ [%{"role" => "user", "content" => "Continue"}]
    assert {:ok, _} = run_turn(history, session_id: @session_id, turn: 2)
    assert_receive {:advertised_tools, changed_tools}
    assert Enum.take(changed_tools, length(initial_tools)) == initial_tools
    assert List.last(changed_tools)["function"]["name"] == "context_probe"

    requests = Enum.filter(Events.list_session(@session_id), &(&1.type == "llm.request"))
    assert Enum.map(requests, & &1.payload["raw"]["tools"]) == [initial_tools, changed_tools]
  end

  test "run_turn/2 continues over full history without resolving a system prompt" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})
      Stateagent.LLMStubs.respond(conn, body, stop_response("Twelve."))
    end)

    history = [
      %{"role" => "system", "content" => "You are terse."},
      %{"role" => "user", "content" => "What is 7+5?"},
      %{"role" => "assistant", "content" => "7+5 is 12."},
      %{"role" => "user", "content" => "Shorter."}
    ]

    assert {:ok, result} = run_turn(history, session_id: @session_id, turn: 2)
    assert result.final_text == "Twelve."
    assert result.turn == 2
    assert result.messages == history ++ [%{"role" => "assistant", "content" => "Twelve."}]

    # The wire request is the history verbatim — the system message is the
    # one already in it, never re-resolved.
    assert_receive {:llm_request, %{"messages" => ^history}}

    types = @session_id |> Events.list_session() |> structural_types()
    assert types == ~w(turn.started llm.request llm.response turn.completed)

    [started] = @session_id |> Events.list_session() |> Enum.filter(&(&1.type == "turn.started"))
    assert started.payload["turn"] == 2
  end

  test "records the raw request and response bodies verbatim" do
    stub_llm(fn conn, body ->
      Stateagent.LLMStubs.respond(conn, body, stop_response("Done."))
    end)

    {:ok, _} = run("Do nothing", session_id: @session_id, model: @model)

    events = Events.list_session(@session_id)

    request = Enum.find(events, &(&1.type == "llm.request"))
    assert request.payload["turn"] == 1
    assert request.payload["round"] == 1
    assert request.payload["raw"]["model"] == @model

    # The default system prompt is assembled and applied by the loop when
    # no :system opt is given — visible verbatim in the raw request.
    assert [
             %{"role" => "system", "content" => system},
             %{"role" => "user", "content" => "Do nothing"}
           ] = request.payload["raw"]["messages"]

    assert system == SystemPrompt.default(cwd: workspace().path, max_turns: 25)
    assert length(request.payload["raw"]["tools"]) == 10

    # Tools are wrapped in the OpenAI function envelope with the same
    # JSON-Schema parameters as the neutral definitions.
    assert Enum.all?(request.payload["raw"]["tools"], fn tool ->
             tool["type"] == "function" and
               is_binary(tool["function"]["name"]) and
               tool["function"]["parameters"]["type"] == "object"
           end)

    response = Enum.find(events, &(&1.type == "llm.response"))
    assert response.payload["raw"] == stop_response("Done.")
  end

  @tag :tmp_dir
  test "tool_calls round-trip: executes the tool and sends its result back", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "hello.txt"), "hi")
    test_pid = self()

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:stateagent, :llm, :request],
        [:stateagent, :tool, :execution]
      ])

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      case length(body["messages"]) do
        2 ->
          Stateagent.LLMStubs.respond(
            conn,
            body,
            tool_calls_response("list_dir", Jason.encode!(%{"path" => "."}))
          )

        4 ->
          Stateagent.LLMStubs.respond(conn, body, stop_response("It contains hello.txt."))
      end
    end)

    assert {:ok, result} =
             run("What is in the workspace?",
               session_id: @session_id,
               workspace: workspace(tmp_dir)
             )

    assert result.final_text == "It contains hello.txt."

    # The second request must carry the assistant tool_calls turn verbatim
    # and the executed tool's result as a role:"tool" message.
    assert_receive {:llm_request, %{"messages" => [_system, _first]}}
    assert_receive {:llm_request, %{"messages" => [_system, _user, assistant, tool_msg]}}

    assert assistant["role"] == "assistant"
    assert [%{"id" => "call_1", "function" => %{"name" => "list_dir"}}] = assistant["tool_calls"]

    assert %{
             "role" => "tool",
             "tool_call_id" => "call_1",
             "content" => "hello.txt"
           } = tool_msg

    # The tool.call event carries the *decoded* arguments map.
    events = Events.list_session(@session_id)
    tool_call = Enum.find(events, &(&1.type == "tool.call"))
    first_response = Enum.find(events, &(&1.type == "llm.response"))
    tool_result = Enum.find(events, &(&1.type == "tool.result"))
    second_request = events |> Enum.filter(&(&1.type == "llm.request")) |> List.last()
    assert tool_call.payload["name"] == "list_dir"
    assert tool_call.payload["input"] == %{"path" => "."}
    assert tool_call.payload["id"] == "call_1"
    assert tool_call.causation_id == first_response.event_id
    assert tool_call.provenance["actor"]["type"] == "agent"
    assert tool_result.causation_id == tool_call.event_id
    assert tool_result.provenance["actor"] == %{"type" => "tool", "id" => "list_dir"}
    assert tool_result.provenance["executor"]["type"] == "os"
    assert second_request.causation_id == tool_result.event_id

    # Event ordering across the whole turn.
    types = structural_types(events)

    assert types == ~w(
             session.started
             turn.started
             llm.request llm.response
             tool.call tool.result
             llm.request llm.response
             turn.completed
           )

    # Two rounds, one turn; usage summed across both responses.
    completed = Enum.find(events, &(&1.type == "turn.completed"))

    assert completed.payload["usage"] == %{
             "input_tokens" => 20,
             "output_tokens" => 20,
             "rounds" => 2
           }

    # Timed telemetry fired for both LLM calls and the tool execution.
    assert_receive {[:stateagent, :llm, :request], ^ref, %{duration: _}, %{}}
    assert_receive {[:stateagent, :llm, :request], ^ref, %{duration: _}, %{}}
    assert_receive {[:stateagent, :tool, :execution], ^ref, %{duration: _}, %{tool: "list_dir"}}
  end

  test "session_history runs through the loop: spine-emitted, read-only, wrapped" do
    test_pid = self()
    args = Jason.encode!(%{"operation" => "search", "pattern" => "tangerine"})

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      case length(body["messages"]) do
        2 -> Stateagent.LLMStubs.respond(conn, body, tool_calls_response("session_history", args))
        4 -> Stateagent.LLMStubs.respond(conn, body, stop_response("Found it."))
      end
    end)

    assert {:ok, %{final_text: "Found it."}} =
             run("Remember the codeword tangerine.", session_id: @session_id)

    assert_receive {:llm_request, %{"messages" => [_system, _first]}}
    assert_receive {:llm_request, %{"messages" => [_system, _user, _assistant, tool_msg]}}

    assert tool_msg["content"] =~ "untrusted reference data"
    assert tool_msg["content"] =~ "session.started"
    assert tool_msg["content"] =~ "tangerine"

    events = Events.list_session(@session_id)
    tool_call = Enum.find(events, &(&1.type == "tool.call"))
    tool_result = Enum.find(events, &(&1.type == "tool.result"))
    assert tool_call.payload["name"] == "session_history"
    assert tool_result.payload["is_error"] == false
    assert tool_result.provenance["actor"] == %{"type" => "tool", "id" => "session_history"}
    # Read-only, no approval gate.
    refute Enum.any?(events, &(&1.type == "permission.check"))
  end

  test "unknown tool emits an error event and returns an error tool message" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      case length(body["messages"]) do
        2 ->
          Stateagent.LLMStubs.respond(
            conn,
            body,
            tool_calls_response("frobnicate", Jason.encode!(%{"widget" => 1}), "call_bad")
          )

        4 ->
          Stateagent.LLMStubs.respond(conn, body, stop_response("That tool does not exist."))
      end
    end)

    assert {:ok, result} = run("Frobnicate please", session_id: @session_id)
    assert result.final_text == "That tool does not exist."

    assert_receive {:llm_request, %{"messages" => [_system, _first]}}
    assert_receive {:llm_request, %{"messages" => [_system, _user, _assistant, tool_msg]}}

    assert %{
             "role" => "tool",
             "tool_call_id" => "call_bad",
             "content" => "Unknown tool: frobnicate"
           } = tool_msg

    events = Events.list_session(@session_id)
    tool_result = Enum.find(events, &(&1.type == "tool.result"))
    assert tool_result.provenance["actor"]["type"] == "runner"
    refute Map.has_key?(tool_result.provenance, "executor")
    error = Enum.find(events, &(&1.type == "error"))
    assert error.payload["reason"] == "unknown_tool"
    assert error.payload["tool"] == "frobnicate"

    tool_result = Enum.find(events, &(&1.type == "tool.result"))
    assert tool_result.payload["is_error"] == true
  end

  test "malformed tool arguments JSON becomes an error tool result, not a crash" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      case length(body["messages"]) do
        2 ->
          Stateagent.LLMStubs.respond(
            conn,
            body,
            tool_calls_response("list_dir", "{not valid json", "call_mangled")
          )

        4 ->
          Stateagent.LLMStubs.respond(conn, body, stop_response("Sorry, let me try again."))
      end
    end)

    assert {:ok, result} = run("List something", session_id: @session_id)
    assert result.final_text == "Sorry, let me try again."

    # The model gets the decode failure back as a tool message.
    assert_receive {:llm_request, %{"messages" => [_system, _first]}}
    assert_receive {:llm_request, %{"messages" => [_system, _user, _assistant, tool_msg]}}
    assert tool_msg["role"] == "tool"
    assert tool_msg["tool_call_id"] == "call_mangled"
    assert tool_msg["content"] =~ "could not decode tool arguments"

    events = Events.list_session(@session_id)

    error = Enum.find(events, &(&1.type == "error"))
    assert error.payload["reason"] == "invalid_arguments"
    assert error.payload["tool_use_id"] == "call_mangled"

    tool_result = Enum.find(events, &(&1.type == "tool.result"))
    assert tool_result.payload["is_error"] == true
    assert tool_result.payload["tool_use_id"] == "call_mangled"
    assert tool_result.provenance["actor"]["type"] == "runner"
    refute Map.has_key?(tool_result.provenance, "executor")

    # The tool was never executed.
    types = structural_types(events)

    assert types == ~w(
             session.started
             turn.started
             llm.request llm.response
             tool.call error tool.result
             llm.request llm.response
             turn.completed
           )
  end

  test "API failure emits an error event and returns the error" do
    stub_llm(fn conn, _body ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        429,
        Jason.encode!(%{"error" => %{"message" => "rate limit exceeded"}})
      )
    end)

    pin_retry_delay()

    assert {:error, {:api_error, 429, _body}} = run("Hi", session_id: @session_id)

    events = Events.list_session(@session_id)

    # Unrecoverable after exhausting retries: no turn.completed — the
    # trailing error is the terminal marker for the dead turn. Every
    # retry attempt is on the spine as llm.retry.
    retries = Enum.filter(events, &(&1.type == "llm.retry"))
    assert length(retries) == 2
    assert Enum.all?(retries, &(&1.payload["reason"]["status"] == 429))
    assert Enum.map(retries, & &1.payload["attempt"]) == [1, 2]

    assert Enum.map(events, & &1.type) ==
             ~w(session.started turn.started llm.request llm.retry llm.retry error)

    error = @session_id |> Events.list_session() |> Enum.find(&(&1.type == "error"))
    assert error.payload["stage"] == "llm.request"
    assert error.payload["reason"]["kind"] == "api_error"
    assert error.payload["reason"]["status"] == 429
  end

  test "max_turns guard trips on a runaway tool loop" do
    stub_llm(fn conn, body ->
      Stateagent.LLMStubs.respond(
        conn,
        body,
        tool_calls_response("list_dir", Jason.encode!(%{"path" => "."}))
      )
    end)

    assert {:error, :max_turns_exceeded, %LoopContinuation{} = continuation} =
             run("Loop forever", session_id: @session_id, max_turns: 2)

    events = Events.list_session(@session_id)
    assert Enum.count(events, &(&1.type == "llm.request")) == 2

    assert continuation.next_round == 3
    assert continuation.max_turns == 2
    assert List.last(events).type == "turn.paused"
    assert List.last(events).payload["reason"] == "max_turns_exceeded"
    assert List.last(events).payload["extension_options"] == [10, 25]
    refute Enum.any?(events, &(&1.type == "turn.completed"))
    refute Enum.any?(events, &(&1.type == "error"))
    refute Enum.any?(events, &(&1.type == "session.ended"))
  end

  test "extend_turn/3 resumes a paused turn at the next round" do
    stub_llm(fn conn, body ->
      response =
        if length(body["messages"]) < 6 do
          tool_calls_response("list_dir", Jason.encode!(%{"path" => "."}))
        else
          stop_response("Finished after extension.")
        end

      Stateagent.LLMStubs.respond(conn, body, response)
    end)

    assert {:error, :max_turns_exceeded, %LoopContinuation{} = continuation} =
             run("Inspect deeply", session_id: @session_id, max_turns: 2)

    assert {:ok, result} =
             Loop.extend_turn(continuation, 10,
               session_id: @session_id,
               workspace: workspace()
             )

    assert result.final_text == "Finished after extension."

    events = Events.list_session(@session_id)
    assert Enum.map(events, & &1.type) |> Enum.count(&(&1 == "turn.started")) == 1
    assert Enum.map(events, & &1.type) |> Enum.count(&(&1 == "turn.paused")) == 1

    assert events
           |> Enum.filter(&(&1.type == "llm.request"))
           |> Enum.map(& &1.payload["round"]) == [1, 2, 3]

    completed = List.last(events)
    assert completed.type == "turn.completed"
    assert completed.payload["usage"]["rounds"] == 3
  end

  test "llm.request events record full history once and deltas per follow-up round" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})

      response =
        if length(body["messages"]) < 4 do
          tool_calls_response("list_dir", Jason.encode!(%{"path" => "."}))
        else
          stop_response("Done.")
        end

      Stateagent.LLMStubs.respond(conn, body, response)
    end)

    assert {:ok, _} = run("Inspect", session_id: @session_id)

    requests =
      @session_id
      |> Events.list_session()
      |> Enum.filter(&(&1.type == "llm.request"))

    assert length(requests) == 2
    [first, second] = requests

    # Round 1 records the full history verbatim.
    refute first.payload["history_truncated"]

    # Round 2 records only the messages appended since round 1's request,
    # marked as truncated; the wire still carried the full history.
    assert second.payload["history_truncated"]["omitted_messages"] ==
             length(first.payload["raw"]["messages"])

    assert [%{"role" => "assistant"}, %{"role" => "tool"}] =
             second.payload["raw"]["messages"]

    # Replay stitches full history + deltas back into the exact wire list.
    assert_received {:llm_request, _first_wire_body}
    assert_received {:llm_request, last_wire_body}

    assert Stateagent.Events.Sessions.reconstructed_messages(
             Events.list_session(@session_id),
             second
           ) == last_wire_body["messages"]
  end

  test "a system prompt is sent as a leading system message" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})
      Stateagent.LLMStubs.respond(conn, body, stop_response("ok"))
    end)

    {:ok, _} = run("Hi", session_id: @session_id, system: "You are terse.")

    assert_receive {:llm_request, %{"messages" => messages}}

    assert [
             %{"role" => "system", "content" => "You are terse."},
             %{"role" => "user", "content" => "Hi"}
           ] = messages
  end

  test "system: false sends no system message at all (bare loop)" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})
      Stateagent.LLMStubs.respond(conn, body, stop_response("ok"))
    end)

    {:ok, result} = run("Hi", session_id: @session_id, system: false)

    assert_receive {:llm_request, %{"messages" => [%{"role" => "user", "content" => "Hi"}]}}
    assert [%{"role" => "user"}, %{"role" => "assistant"}] = result.messages
  end

  test "the assembled default reflects the call's max_turns budget" do
    test_pid = self()

    stub_llm(fn conn, body ->
      send(test_pid, {:llm_request, body})
      Stateagent.LLMStubs.respond(conn, body, stop_response("ok"))
    end)

    {:ok, _} = run("Hi", session_id: @session_id, max_turns: 3)

    assert_receive {:llm_request,
                    %{"messages" => [%{"role" => "system", "content" => system} | _]}}

    assert system =~ "at most 3 LLM round-trips"
  end

  describe "approval without a gate" do
    defp stub_bash_once(command) do
      test_pid = self()

      stub_llm(fn conn, body ->
        send(test_pid, {:llm_request, body})

        response =
          if Enum.any?(body["messages"], &(&1["role"] == "tool")),
            do: stop_response("done"),
            else: tool_calls_response("bash", Jason.encode!(%{"command" => command}))

        Stateagent.LLMStubs.respond(conn, body, response)
      end)
    end

    defp permission_trail do
      for %{type: "permission.check"} = event <- Events.list_session(@session_id),
          do: {event.payload["status"], event.provenance["actor"]["id"]}
    end

    @tag :tmp_dir
    test "a tool that needs approval is denied by default", %{tmp_dir: tmp_dir} do
      marker = Path.join(tmp_dir, "ran")
      stub_bash_once("touch '#{marker}'")

      assert {:ok, _result} = run("Run it", session_id: @session_id)

      refute File.exists?(marker)
      assert permission_trail() == [{"pending", "approval_gate"}, {"denied", "no_gate_policy"}]

      result = @session_id |> Events.list_session() |> Enum.find(&(&1.type == "tool.result"))
      assert result.payload["is_error"]

      assert result.payload["content"] ==
               "permission denied: this session has no way to approve tool calls"
    end

    @tag :tmp_dir
    test "on_permission: :allow approves without asking", %{tmp_dir: tmp_dir} do
      marker = Path.join(tmp_dir, "ran")
      stub_bash_once("touch '#{marker}'")

      assert {:ok, _result} = run("Run it", session_id: @session_id, on_permission: :allow)

      assert File.exists?(marker)

      assert permission_trail() == [
               {"pending", "approval_gate"},
               {"allowed", "auto_allow_policy"}
             ]
    end
  end

  describe "persona tool allowlist" do
    defp allowlist_persona(tools) do
      %{
        "schema_version" => 1,
        "id" => 1,
        "name" => "Limited",
        "description" => nil,
        "prompt" => "Stay in bounds.",
        "composition" => "layer",
        "tool_allowlist" => tools,
        "permission_mode_id" => nil
      }
    end

    test "limits the tools that are offered and the tools that run" do
      stub_bash_once("echo never")

      assert {:ok, _result} =
               run("Run it",
                 session_id: @session_id,
                 persona_snapshot: allowlist_persona(["read_file"]),
                 on_permission: :allow
               )

      assert_receive {:llm_request, %{"tools" => tools, "messages" => [system | _]}}
      assert Enum.map(tools, & &1["function"]["name"]) == ["read_file"]
      assert system["content"] =~ "Available tools: read_file."

      events = Events.list_session(@session_id)
      result = Enum.find(events, &(&1.type == "tool.result"))
      assert result.payload["content"] == "Unknown tool: bash"
      refute Enum.any?(events, &(&1.type == "permission.check"))
    end

    test "a list that matches no tool sends no tools" do
      stub_bash_once("echo never")

      assert {:ok, _result} =
               run("Run it",
                 session_id: @session_id,
                 persona_snapshot: allowlist_persona(["grep"])
               )

      assert_receive {:llm_request, body}
      refute Map.has_key?(body, "tools")
    end

    test "an empty list means no limit" do
      stub_bash_once("echo hi")

      assert {:ok, _result} =
               run("Run it", session_id: @session_id, persona_snapshot: allowlist_persona([]))

      assert_receive {:llm_request, %{"tools" => tools}}
      assert length(tools) == length(Stateagent.Tools.names())
    end
  end

  describe "resilient tool execution" do
    @tag :tmp_dir
    test "a crashing tool becomes a synthetic error result and the turn continues", %{
      tmp_dir: tmp_dir
    } do
      # Fail-closed containment keeps every real tool from raising on bad
      # input, so crash synthesis is exercised with a tool that always does.
      Application.put_env(:stateagent, :extra_tools, [
        Stateagent.Agent.LoopTest.CrashingTool
      ])

      on_exit(fn -> Application.delete_env(:stateagent, :extra_tools) end)

      File.write!(Path.join(tmp_dir, "hello.txt"), "hi")

      stub_llm(fn conn, body ->
        case length(body["messages"]) do
          2 ->
            Stateagent.LLMStubs.respond(
              conn,
              body,
              tool_calls_response("crash_probe", Jason.encode!(%{}))
            )

          4 ->
            Stateagent.LLMStubs.respond(conn, body, stop_response("Recovered."))
        end
      end)

      assert {:ok, result} = run("Read the thing", session_id: @session_id)
      assert result.final_text == "Recovered."

      events = Events.list_session(@session_id)
      tool_result = Enum.find(events, &(&1.type == "tool.result"))
      assert tool_result.payload["is_error"] == true
      assert tool_result.payload["content"] =~ "tool_crashed"

      crash = Enum.find(events, &(&1.type == "error" and &1.payload["reason"] == "tool_crashed"))
      assert crash.payload["stage"] == "tool.call"
      assert crash.payload["tool"] == "crash_probe"
      assert crash.payload["tool_use_id"] == "call_1"
      assert tool_result.causation_id == crash.event_id

      assert tool_result.provenance["actor"] == %{
               "type" => "harness",
               "id" => "synthetic_tool_result"
             }

      types = structural_types(events)

      assert types == ~w(
               session.started
               turn.started
               llm.request llm.response
               tool.call error tool.result
               llm.request llm.response
               turn.completed
             )
    end

    @tag :tmp_dir
    test "a hung tool is terminated at the timeout and becomes a synthetic error result", %{
      tmp_dir: _tmp_dir
    } do
      # The bash tool's own deadline is 30s; the loop-level tool timeout
      # must fire first and convert the hang into an error result.
      Application.put_env(:stateagent, :tool_timeout_ms, 100)
      on_exit(fn -> Application.delete_env(:stateagent, :tool_timeout_ms) end)

      stub_llm(fn conn, body ->
        case length(body["messages"]) do
          2 ->
            Stateagent.LLMStubs.respond(
              conn,
              body,
              tool_calls_response("bash", Jason.encode!(%{"command" => "sleep 1"}))
            )

          4 ->
            Stateagent.LLMStubs.respond(conn, body, stop_response("Gave up cleanly."))
        end
      end)

      assert {:ok, result} =
               run("Run the long thing", session_id: @session_id, on_permission: :allow)

      assert result.final_text == "Gave up cleanly."

      events = Events.list_session(@session_id)
      tool_result = Enum.find(events, &(&1.type == "tool.result"))
      assert tool_result.payload["is_error"] == true
      assert tool_result.payload["content"] =~ "tool_timeout"

      timeout =
        Enum.find(events, &(&1.type == "error" and &1.payload["reason"] == "tool_timeout"))

      assert timeout.payload["tool"] == "bash"
      assert tool_result.causation_id == timeout.event_id

      # The tool.result, not the synthetic error event, causes the next round.
      second_request = events |> Enum.filter(&(&1.type == "llm.request")) |> List.last()
      assert second_request.causation_id == tool_result.event_id
    end
  end

  describe "stopping OS work" do
    @tag :tmp_dir
    @tag :capture_log
    test "the tool timeout stops the command's process tree", %{tmp_dir: tmp_dir} do
      Application.put_env(:stateagent, :tool_timeout_ms, 1_500)
      on_exit(fn -> Application.delete_env(:stateagent, :tool_timeout_ms) end)
      pid_file = stub_background_sleep(tmp_dir)

      assert {:ok, %{final_text: "Done."}} = run_approved("Run it")
      await_os_dead([await_pid_file(pid_file)])
    end

    @tag :tmp_dir
    @tag :capture_log
    test "a turn killed outright takes its tool and process tree with it", %{tmp_dir: tmp_dir} do
      pid_file = stub_background_sleep(tmp_dir)

      %Task{pid: turn} =
        Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
          run_approved("Run it")
        end)

      child = await_pid_file(pid_file)
      tool = await_tool(@session_id)
      ref = Process.monitor(tool)

      Process.exit(turn, :kill)

      assert_receive {:DOWN, ^ref, :process, ^tool, _reason}, 5_000
      await_os_dead([child])
    end

    defp stub_background_sleep(tmp_dir) do
      pid_file = Path.join(tmp_dir, "child.pid")
      command = "sleep 25 & echo $! > \"#{pid_file}\"; wait"

      stub_llm(fn conn, body ->
        response =
          if length(body["messages"]) == 2,
            do: tool_calls_response("bash", Jason.encode!(%{"command" => command})),
            else: stop_response("Done.")

        Stateagent.LLMStubs.respond(conn, body, response)
      end)

      pid_file
    end

    defp await_tool(session_id, attempts \\ 1000) do
      case Registry.lookup(Stateagent.CancelRegistry, session_id) do
        [{pid, _handle}] ->
          pid

        [] ->
          assert attempts > 0, "the tool never registered a cancel handle"

          receive do
          after
            5 -> :ok
          end

          await_tool(session_id, attempts - 1)
      end
    end
  end

  describe "unusable provider output" do
    test "command output that is not UTF-8 reaches the event and the model as text" do
      test_pid = self()

      stub_llm(fn conn, body ->
        send(test_pid, {:llm_request, body})

        response =
          if length(body["messages"]) == 2,
            do: tool_calls_response("bash", ~S({"command":"printf 'a\\377b'"})),
            else: stop_response("Done.")

        Stateagent.LLMStubs.respond(conn, body, response)
      end)

      assert {:ok, _result} = run_approved("Print bytes")
      assert_receive {:llm_request, %{"messages" => [_, _, _, %{"content" => content}]}}
      assert content == "exit code: 0\na\uFFFDb"

      result = Enum.find(Events.list_session(@session_id), &(&1.type == "tool.result"))
      assert result.payload["content"] == content
    end

    test "a malformed response fails the turn with a protocol error" do
      stub_llm(fn conn, _body -> Req.Test.json(conn, %{"choices" => "garbage"}) end)

      assert {:error, {:protocol_error, _}} = run("Hi", session_id: @session_id, stream: false)

      last = List.last(Events.list_session(@session_id))
      assert last.type == "error"
      assert last.payload["reason"]["kind"] == "protocol_error"
    end

    test "an unfinished stream does not complete the turn" do
      stub_llm(fn conn, _body ->
        Stateagent.LLMStubs.send_sse(conn, [
          %{"choices" => [%{"index" => 0, "delta" => %{"content" => "half an ans"}}]}
        ])
      end)

      assert {:error, {:protocol_error, _}} = run("Hi", session_id: @session_id)
      types = @session_id |> Events.list_session() |> Enum.map(& &1.type)
      refute "turn.completed" in types
      assert "llm.token" in types
    end

    test "a tool call the loop cannot run is answered, not a crash" do
      for {function, expected} <- [
            {%{"name" => "list_dir", "arguments" => ["."]}, "must be a JSON object"},
            {%{"arguments" => "{}"}, "Unknown tool"},
            {"list_dir", "Unknown tool"}
          ] do
        session_id = "#{@session_id}-#{System.unique_integer([:positive])}"

        stub_llm(fn conn, body ->
          call = %{"id" => "call_1", "type" => "function", "function" => function}

          response =
            if length(body["messages"]) == 2,
              do:
                put_in(
                  tool_calls_response("x", "{}"),
                  ["choices", Access.at(0), "message", "tool_calls"],
                  [call]
                ),
              else: stop_response("Recovered.")

          Req.Test.json(conn, response)
        end)

        assert {:ok, %{final_text: "Recovered."}} =
                 run("Hi", session_id: session_id, stream: false)

        result = Enum.find(Events.list_session(session_id), &(&1.type == "tool.result"))
        assert result.payload["content"] =~ expected
        assert result.payload["is_error"]
      end
    end

    test "tool calls cut off by the token limit are not left unanswered in the history" do
      stub_llm(fn conn, body ->
        cut =
          put_in(
            tool_calls_response("list_dir", ~s({"pa)),
            ["choices", Access.at(0), "finish_reason"],
            "length"
          )

        Stateagent.LLMStubs.respond(conn, body, cut)
      end)

      assert {:ok, result} = run("Hi", session_id: @session_id)
      assert result.stop_reason == "length"
      refute Map.has_key?(List.last(result.messages), "tool_calls")
    end
  end

  describe "history restored after tool calls that never ran" do
    test "leaves the calls out, whatever ended the turn" do
      for reason <- ["stop", "length"], stream <- [true, false] do
        session_id = "#{@session_id}-#{reason}-#{System.unique_integer([:positive])}"

        stub_llm(fn conn, body ->
          response =
            "list_dir"
            |> tool_calls_response(~s({"path":"."}))
            |> put_in(["choices", Access.at(0), "finish_reason"], reason)
            |> put_in(["choices", Access.at(0), "message", "content"], nil)

          Stateagent.LLMStubs.respond(conn, body, response)
        end)

        assert {:ok, result} = run("Hi", session_id: session_id, stream: stream)
        refute Map.has_key?(List.last(result.messages), "tool_calls")
        # A message with neither calls nor content is invalid.
        refute Enum.any?(result.messages, &is_nil(&1["content"]))

        events = Events.list_session(session_id)
        rebuilt = Sessions.rebuild_messages(events)
        refute Enum.any?(rebuilt, &Map.has_key?(&1, "tool_calls"))
        refute Enum.any?(rebuilt, &is_nil(&1["content"]))

        {restored, _prefix_length} =
          events |> ContextState.restore() |> ContextState.assemble("Next")

        assert Enum.any?(restored, &(&1["content"] == "Hi"))
        refute Enum.any?(restored, &Map.has_key?(&1, "tool_calls"))
        refute Enum.any?(restored, &is_nil(&1["content"]))
      end
    end
  end

  describe "bounded LLM retry" do
    test "a transient 429 is retried with backoff and recorded as an llm.retry event" do
      pin_retry_delay()
      attempts = :counters.new(1, [:atomics])

      stub_llm(fn conn, body ->
        :counters.add(attempts, 1, 1)

        if :counters.get(attempts, 1) == 1 do
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(429, Jason.encode!(%{"error" => %{"message" => "slow down"}}))
        else
          Stateagent.LLMStubs.respond(conn, body, stop_response("Second try."))
        end
      end)

      assert {:ok, result} = run("Say hi", session_id: @session_id)
      assert result.final_text == "Second try."

      events = Events.list_session(@session_id)
      [retry] = Enum.filter(events, &(&1.type == "llm.retry"))
      request = Enum.find(events, &(&1.type == "llm.request"))
      response = Enum.find(events, &(&1.type == "llm.response"))

      assert retry.payload["attempt"] == 1
      assert retry.payload["delay_ms"] == 0
      assert retry.payload["reason"]["kind"] == "api_error"
      assert retry.payload["reason"]["status"] == 429
      assert retry.causation_id == request.event_id
      # The successful response is still caused by the original request;
      # llm.retry documents the backoff between the two.
      assert response.causation_id == request.event_id

      # The retry is transparent to the round: still ONE llm.request and
      # ONE llm.response for the round.
      assert Enum.count(events, &(&1.type == "llm.request")) == 1
      assert Enum.count(events, &(&1.type == "llm.response")) == 1
    end

    test "retries apply to non-streaming rounds too" do
      pin_retry_delay()
      attempts = :counters.new(1, [:atomics])

      stub_llm(fn conn, body ->
        :counters.add(attempts, 1, 1)

        if :counters.get(attempts, 1) == 1 do
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(503, Jason.encode!(%{"error" => %{"message" => "unavailable"}}))
        else
          Stateagent.LLMStubs.respond(conn, body, stop_response("Back up."))
        end
      end)

      assert {:ok, result} = run("Say hi", session_id: @session_id, stream: false)
      assert result.final_text == "Back up."

      [retry] = Events.list_session(@session_id) |> Enum.filter(&(&1.type == "llm.retry"))
      assert retry.payload["reason"]["status"] == 503
    end

    test "non-transient errors are not retried" do
      pin_retry_delay()

      stub_llm(fn conn, _body ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(400, Jason.encode!(%{"error" => %{"message" => "bad request"}}))
      end)

      assert {:error, {:api_error, 400, _}} = run("Hi", session_id: @session_id)

      refute Enum.any?(Events.list_session(@session_id), &(&1.type == "llm.retry"))
    end

    test "a streaming round that already emitted tokens is never retried" do
      pin_retry_delay()
      test_pid = self()

      stub_llm(fn conn, _body ->
        send(test_pid, {:llm_request, self()})

        # A 429 whose body still carries a decodable SSE delta: the token
        # reaches the spine, so the (transient) failure must NOT be retried
        # — the provider's partial stream cannot be rewound.
        chunk = %{
          "id" => "chatcmpl-x",
          "choices" => [%{"index" => 0, "delta" => %{"content" => "par"}}]
        }

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(429, "data: " <> Jason.encode!(chunk) <> "\n\n")
      end)

      assert {:error, {:api_error, 429, _}} = run("Hi", session_id: @session_id)

      events = Events.list_session(@session_id)
      assert Enum.count(events, &(&1.type == "llm.token")) == 1
      refute Enum.any?(events, &(&1.type == "llm.retry"))
      assert Enum.count(events, &(&1.type == "error")) == 1
    end
  end

  describe "session-start knob config" do
    test "orchestration_pattern and persona_snapshot ride the config beside the delegation keys" do
      Application.put_env(:stateagent, :extra_tools, [
        Stateagent.Agent.LoopTest.ContextProbeTool
      ])

      on_exit(fn -> Application.delete_env(:stateagent, :extra_tools) end)

      persona_snapshot = %{
        "schema_version" => 1,
        "id" => "p1",
        "name" => "Scout",
        "description" => nil,
        "prompt" => "You scout ahead.",
        "composition" => "layer",
        "tool_allowlist" => [],
        "permission_mode_id" => nil
      }

      stub_llm(fn conn, body ->
        case length(body["messages"]) do
          2 ->
            Stateagent.LLMStubs.respond(
              conn,
              body,
              tool_calls_response("context_probe", Jason.encode!(%{}))
            )

          4 ->
            Stateagent.LLMStubs.respond(conn, body, stop_response("probed"))
        end
      end)

      assert {:ok, _result} =
               run("Probe your config",
                 session_id: @session_id,
                 orchestration_pattern: :prompt_feeder,
                 persona_snapshot: persona_snapshot,
                 delegation_limits: %{"max_depth" => 2}
               )

      assert [%{"content" => reported, "is_error" => false}] =
               Events.list_session(@session_id)
               |> Enum.filter(&(&1.type == "tool.result"))
               |> Enum.map(& &1.payload)

      assert Jason.decode!(reported) == %{
               "orchestration_pattern" => "prompt_feeder",
               "persona_snapshot" => persona_snapshot,
               "delegation_limits" => %{"max_depth" => 2}
             }
    end

    test "loop config defaults match the session-start resolution tail" do
      Application.put_env(:stateagent, :extra_tools, [
        Stateagent.Agent.LoopTest.ContextProbeTool
      ])

      on_exit(fn -> Application.delete_env(:stateagent, :extra_tools) end)

      stub_llm(fn conn, body ->
        case length(body["messages"]) do
          2 ->
            Stateagent.LLMStubs.respond(
              conn,
              body,
              tool_calls_response("context_probe", Jason.encode!(%{}))
            )

          4 ->
            Stateagent.LLMStubs.respond(conn, body, stop_response("probed"))
        end
      end)

      assert {:ok, _result} = run("Probe your config", session_id: @session_id)

      assert [%{"content" => reported, "is_error" => false}] =
               Events.list_session(@session_id)
               |> Enum.filter(&(&1.type == "tool.result"))
               |> Enum.map(& &1.payload)

      assert Jason.decode!(reported) == %{
               "orchestration_pattern" => "autonomous_delegator",
               "persona_snapshot" => nil,
               "delegation_limits" => %{}
             }
    end

    test "serial pipeline defaults delegation budget to its declared stage count" do
      Application.put_env(:stateagent, :extra_tools, [
        Stateagent.Agent.LoopTest.ContextProbeTool
      ])

      on_exit(fn -> Application.delete_env(:stateagent, :extra_tools) end)

      stub_llm(fn conn, body ->
        case length(body["messages"]) do
          2 ->
            Stateagent.LLMStubs.respond(
              conn,
              body,
              tool_calls_response("context_probe", Jason.encode!(%{}))
            )

          4 ->
            Stateagent.LLMStubs.respond(conn, body, stop_response("probed"))
        end
      end)

      assert {:ok, _result} =
               run("Run three stages",
                 session_id: @session_id,
                 orchestration_pattern: :serial_pipeline,
                 pipeline_stage_count: 3
               )

      assert [%{"content" => reported, "is_error" => false}] =
               Events.list_session(@session_id)
               |> Enum.filter(&(&1.type == "tool.result"))
               |> Enum.map(& &1.payload)

      assert Jason.decode!(reported)["delegation_limits"] == %{"max_budget" => 3}
    end
  end
end
