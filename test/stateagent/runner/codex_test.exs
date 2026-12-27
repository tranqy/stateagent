defmodule Stateagent.Runner.CodexTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events
  alias Stateagent.Events.Transcript
  alias Stateagent.Runner.Codex
  alias Stateagent.Runner.Codex.Provider
  alias Stateagent.Test.CommandStub
  alias Stateagent.Test.RunnerSelectionPolicy
  alias Stateagent.Workspaces.Workspace

  test "starts codex exec, preserves NDJSON, and returns the thread handle" do
    session_id = "codex-first-#{System.unique_integer([:positive])}"
    correlation_id = Ecto.UUID.generate()

    assert {:ok, result} =
             Codex.first_turn("inspect this", opts(session_id, correlation_id))

    assert_receive {:command_invocation,
                    %{
                      executable: "codex",
                      args: [
                        "exec",
                        "--json",
                        "--model",
                        "gpt-5.4",
                        "--sandbox",
                        "workspace-write",
                        "-c",
                        "approval_policy=\"on-request\"",
                        "inspect this"
                      ],
                      stdin: :null,
                      cd: cd
                    }}

    assert cd == System.tmp_dir!()

    assert result.runner_state == %{thread_id: "thread-1"}
    assert result.final_text == "done"
    assert result.stop_reason == "stop"

    events = Events.list_session(session_id)

    assert Enum.map(events, & &1.type) == [
             "turn.started",
             "runner.raw",
             "runner.raw",
             "llm.response",
             "runner.raw",
             "turn.completed"
           ]

    thread_line = ~s({"type":"thread.started","thread_id":"thread-1"})
    assert Enum.at(events, 1).payload["raw"] == thread_line
    assert Enum.at(events, 1).correlation_id == correlation_id
    assert Enum.at(events, 1).causation_id == Enum.at(events, 0).event_id
    assert Enum.at(events, 2).causation_id == Enum.at(events, 1).event_id

    assert Enum.any?(Transcript.fold(events), fn item ->
             item.kind == :assistant and item.text == "done"
           end)
  end

  test "resumes the exact opaque thread and normalizes command items" do
    session_id = "codex-resume-#{System.unique_integer([:positive])}"

    opts =
      opts(session_id, Ecto.UUID.generate(),
        turn: 2,
        codex_stub_lines: [
          ~s({"type":"item.started","item":{"id":"cmd-1","type":"command_execution","command":"pwd"}}),
          ~s({"type":"item.completed","item":{"id":"cmd-1","type":"command_execution","aggregated_output":"/tmp","exit_code":0}}),
          ~s({"type":"item.completed","item":{"id":"msg-1","type":"agent_message","text":"ok"}}),
          ~s({"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":2}})
        ]
      )

    assert {:ok, result} = Codex.continue_turn(%{thread_id: "thread-1"}, "continue", opts)

    assert_receive {:command_invocation,
                    %{
                      executable: "codex",
                      args: [
                        "exec",
                        "--json",
                        "--model",
                        "gpt-5.4",
                        "--sandbox",
                        "workspace-write",
                        "-c",
                        "approval_policy=\"on-request\"",
                        "resume",
                        "thread-1",
                        "continue"
                      ],
                      stdin: :null,
                      cd: cd
                    }}

    assert cd == System.tmp_dir!()

    assert result.turn == 2

    events = Events.list_session(session_id)

    assert Enum.map(events, & &1.type) == [
             "turn.started",
             "runner.raw",
             "tool.call",
             "runner.raw",
             "tool.result",
             "runner.raw",
             "llm.response",
             "runner.raw",
             "turn.completed"
           ]

    call = Enum.find(events, &(&1.type == "tool.call"))
    result_event = Enum.find(events, &(&1.type == "tool.result"))

    assert call.payload["name"] == "command_execution"
    assert call.payload["input"] == %{"command" => "pwd"}
    assert call.payload["tool_use_id"] == "cmd-1"
    assert get_in(call.payload, ["wire", "item", "command"]) == "pwd"

    assert result_event.payload["content"] == "/tmp"
    refute result_event.payload["is_error"]
    assert result_event.payload["tool_use_id"] == "cmd-1"

    assert %{kind: :tool, name: "command_execution", input: %{"command" => "pwd"}} =
             Enum.find(Transcript.fold(events), &(&1.kind == :tool))
  end

  test "marks failed Codex command results as transcript errors" do
    session_id = "codex-command-error-#{System.unique_integer([:positive])}"

    opts =
      opts(session_id, Ecto.UUID.generate(),
        codex_stub_lines: [
          ~s({"type":"item.started","item":{"id":"cmd-fail","type":"command_execution","command":"false"}}),
          ~s({"type":"item.completed","item":{"id":"cmd-fail","type":"command_execution","aggregated_output":"failed","exit_code":1,"status":"failed"}}),
          ~s({"type":"item.completed","item":{"id":"msg-1","type":"agent_message","text":"handled"}}),
          ~s({"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":2}})
        ]
      )

    assert {:ok, _result} = Codex.continue_turn(%{thread_id: "thread-1"}, "continue", opts)

    assert %{kind: :tool, result: %{content: "failed", is_error: true}} =
             Events.list_session(session_id)
             |> Transcript.fold()
             |> Enum.find(&(&1.kind == :tool))
  end

  test "normalizes MCP success and failure while preserving the exact wire maps" do
    success_call = %{
      "type" => "item.started",
      "item" => %{
        "id" => "mcp-1",
        "type" => "mcp_tool_call",
        "server" => "notes",
        "tool" => "get_note",
        "arguments" => %{"ref" => "note-7"}
      }
    }

    success_result = %{
      "type" => "item.completed",
      "item" =>
        Map.merge(success_call["item"], %{
          "result" => %{"content" => [%{"type" => "text", "text" => "found"}]},
          "status" => "completed"
        })
    }

    failure_result = %{
      "type" => "item.completed",
      "item" => %{
        "id" => "mcp-2",
        "type" => "mcp_tool_call",
        "server" => "notes",
        "tool" => "get_note",
        "arguments" => %{"ref" => "note-missing"},
        "error" => %{"message" => "not found"},
        "status" => "failed"
      }
    }

    state = Provider.initial_state("thread-1")
    {state, [{"tool.call", call_payload}]} = Provider.consume(success_call, state)
    {state, [{"tool.result", result_payload}]} = Provider.consume(success_result, state)
    {_state, [{"tool.result", failure_payload}]} = Provider.consume(failure_result, state)

    assert call_payload == %{
             "id" => "mcp-1",
             "tool_use_id" => "mcp-1",
             "name" => "notes.get_note",
             "input" => %{"ref" => "note-7"},
             "wire" => success_call
           }

    assert result_payload["content"] == success_result["item"]["result"]
    refute result_payload["is_error"]
    assert result_payload["wire"] === success_result
    assert failure_payload["content"] == %{"message" => "not found"}
    assert failure_payload["is_error"]
    assert failure_payload["wire"] === failure_result
  end

  test "normalizes web search success and failure while preserving the exact wire maps" do
    call = %{
      "type" => "item.started",
      "item" => %{
        "id" => "search-1",
        "type" => "web_search",
        "query" => "Phoenix LiveView streams"
      }
    }

    success = %{
      "type" => "item.completed",
      "item" =>
        Map.merge(call["item"], %{
          "results" => [%{"title" => "Streams", "url" => "https://example.test/streams"}],
          "status" => "completed"
        })
    }

    failure = %{
      "type" => "item.completed",
      "item" => %{
        "id" => "search-2",
        "type" => "web_search",
        "query" => "unavailable",
        "status" => "failed"
      }
    }

    state = Provider.initial_state("thread-1")
    {state, [{"tool.call", call_payload}]} = Provider.consume(call, state)
    {state, [{"tool.result", success_payload}]} = Provider.consume(success, state)
    {_state, [{"tool.result", failure_payload}]} = Provider.consume(failure, state)

    assert call_payload["name"] == "web_search"
    assert call_payload["input"] == %{"query" => "Phoenix LiveView streams"}
    assert call_payload["wire"] === call
    assert success_payload["content"] == success["item"]["results"]
    refute success_payload["is_error"]
    assert success_payload["wire"] === success
    assert failure_payload["content"] == %{"query" => "unavailable"}
    assert failure_payload["is_error"]
    assert failure_payload["wire"] === failure
  end

  test "legacy wire-only Codex tools fold identically to normalized events" do
    for {item, expected_name, expected_input, expected_content, expected_error?} <- [
          {%{
             "id" => "command-legacy",
             "type" => "command_execution",
             "command" => "false",
             "aggregated_output" => "failed",
             "exit_code" => 1
           }, "command_execution", %{"command" => "false"}, "failed", true},
          {%{
             "id" => "mcp-legacy",
             "type" => "mcp_tool_call",
             "server" => "notes",
             "tool" => "get_note",
             "arguments" => %{"ref" => "note-7"},
             "result" => %{"ok" => true}
           }, "notes.get_note", %{"ref" => "note-7"}, %{"ok" => true}, false},
          {%{
             "id" => "search-legacy",
             "type" => "web_search",
             "query" => "events",
             "results" => [%{"title" => "Event spine"}]
           }, "web_search", %{"query" => "events"}, [%{"title" => "Event spine"}], false}
        ] do
      legacy = legacy_tool_events(item)

      normalized =
        normalized_tool_events(
          item,
          expected_name,
          expected_input,
          expected_content,
          expected_error?
        )

      assert [legacy_tool] = Transcript.fold(legacy)
      assert [normalized_tool] = Transcript.fold(normalized)

      assert transcript_tool_shape(legacy_tool) == transcript_tool_shape(normalized_tool)
    end
  end

  test "retains non-JSON output verbatim and emits a trailing error on process failure" do
    session_id = "codex-error-#{System.unique_integer([:positive])}"

    opts =
      opts(session_id, Ecto.UUID.generate(),
        codex_stub_lines: ["fatal output"],
        codex_stub_result: {:ok, 7}
      )

    assert {:error, {:exit_status, 7}} = Codex.first_turn("fail", opts)

    assert [started, raw, error] = Events.list_session(session_id)
    assert started.type == "turn.started"
    assert raw.type == "runner.raw"
    assert raw.payload["raw"] == "fatal output"
    assert error.type == "error"
    refute Enum.any?([started, raw, error], &(&1.type == "turn.completed"))
  end

  test "treats a turn.failed wire event as a trailing runner error" do
    session_id = "codex-turn-failed-#{System.unique_integer([:positive])}"

    opts =
      opts(session_id, Ecto.UUID.generate(),
        codex_stub_lines: [
          ~s({"type":"thread.started","thread_id":"thread-failed"}),
          ~s({"type":"turn.failed","error":{"message":"model unavailable"}})
        ]
      )

    assert {:error, :turn_failed, %{thread_id: "thread-failed"}} =
             Codex.first_turn("fail", opts)

    events = Events.list_session(session_id)
    assert List.last(events).type == "error"
    assert Enum.at(events, -2).payload["raw"] =~ "turn.failed"
    refute Enum.any?(events, &(&1.type == "turn.completed"))
  end

  test "an invalid workspace cwd becomes an observable command error" do
    session_id = "codex-invalid-cwd-#{System.unique_integer([:positive])}"
    missing = Path.join(System.tmp_dir!(), "missing-#{Ecto.UUID.generate()}")

    run_opts =
      opts(session_id, Ecto.UUID.generate(),
        command_runner: Stateagent.Runner.PortCommand,
        codex_executable: "true",
        workspace: %Workspace{
          kind: :temporary,
          path: missing,
          project_id: nil,
          session_id: session_id
        }
      )

    assert {:error, {:command_error, {:invalid_working_directory, ^missing, :enoent}}} =
             Codex.first_turn("hello", run_opts)

    assert Events.list_session(session_id) |> List.last() |> Map.fetch!(:type) == "error"
  end

  test "rejects all raw arguments under a bound policy before launching codex" do
    raw_argument_variants = [
      ["--add-dir", "opaque-directory"],
      ["--add-dir=opaque-directory"],
      ["--oss"],
      ["--local-provider", "opaque-provider"],
      ["--local-provider=opaque-provider"],
      ["-c", "model=opaque-model"],
      ["-c=model=opaque-model"],
      ["--config", "model=opaque-model"],
      ["--config=model=opaque-model"]
    ]

    for codex_args <- raw_argument_variants do
      session_id = "codex-conflict-#{System.unique_integer([:positive])}"
      run_opts = opts(session_id, Ecto.UUID.generate(), codex_args: codex_args)

      assert {:error, {:selection_raw_arguments_forbidden, "codex"}} =
               Codex.first_turn("do not launch", run_opts)

      refute_receive {:command_invocation, _}

      assert [%{type: "error", payload: %{"reason" => "selection_policy_rejected"}}] =
               Events.list_session(session_id)
    end
  end

  test "keeps legacy direct command repository-check arguments when no policy is bound" do
    spec =
      Provider.command("inspect",
        session_id: "legacy-codex",
        workspace: %Workspace{
          kind: :temporary,
          path: System.tmp_dir!(),
          project_id: nil,
          session_id: "legacy-codex"
        },
        model: "legacy-model",
        selection_permission_args: [],
        codex_args: ["--skip-git-repo-check"]
      )

    assert Enum.slice(spec.args, -2, 2) == ["--skip-git-repo-check", "inspect"]
  end

  test "maps the selected unrestricted mode to Codex's dedicated bypass flag" do
    session_id = "codex-bypass-#{System.unique_integer([:positive])}"

    selections =
      RunnerSelectionPolicy.build(
        "codex",
        "gpt-5.4",
        %{sandbox: "danger-full-access", approval_policy: "never", bypass: true}
      )

    assert {:ok, _result} =
             Codex.first_turn(
               "inspect",
               opts(session_id, Ecto.UUID.generate(), selections: selections)
             )

    assert_receive {:command_invocation, %{args: args}}

    assert args == [
             "exec",
             "--json",
             "--model",
             "gpt-5.4",
             "--dangerously-bypass-approvals-and-sandbox",
             "inspect"
           ]
  end

  describe "persona snapshot injection" do
    test ":layer rides -c developer_instructions" do
      persona = persona("layer", "Be terse.\nStay polite.")
      spec = Provider.command("inspect", persona_opts(persona_snapshot: persona))

      assert spec.args ==
               ["exec", "--json", "--model", "gpt-5.4"] ++
                 persona_permission_args() ++
                 ["-c", "developer_instructions=#{inspect(persona["prompt"])}", "inspect"]
    end

    test ":replace is file-mediated via -c model_instructions_file" do
      persona = persona("replace", "# Replacement\nYou are someone else.")
      opts = persona_opts(session_id: "codex-persona-replace", persona_snapshot: persona)
      path = Provider.instructions_file_path(opts)
      on_exit(fn -> File.rm(path) end)

      spec = Provider.command("inspect", opts)

      assert spec.args ==
               ["exec", "--json", "--model", "gpt-5.4"] ++
                 persona_permission_args() ++
                 ["-c", "model_instructions_file=#{inspect(path)}", "inspect"]

      # The staged file carries the snapshot's full text — the raw llm.request
      # only shows the path.
      assert File.read!(path) == persona["prompt"]
    end

    test ":replace degrades to :layer when staging the instructions file fails" do
      opts =
        persona_opts(
          session_id: "codex-persona-degrade",
          persona_snapshot: persona("replace", "You are someone else.")
        )

      path = Provider.instructions_file_path(opts)
      File.mkdir_p!(path)
      on_exit(fn -> File.rm_rf(path) end)

      spec = Provider.command("inspect", opts)

      assert "developer_instructions=#{inspect(opts[:persona_snapshot]["prompt"])}" in spec.args
      refute Enum.any?(spec.args, &String.starts_with?(&1, "model_instructions_file="))
    end

    test "a per-call system override outranks the persona" do
      spec =
        Provider.command(
          "inspect",
          persona_opts(
            system: "custom",
            persona_snapshot: persona("replace", "You are someone else.")
          )
        )

      assert spec.args ==
               ["exec", "--json", "--model", "gpt-5.4"] ++
                 persona_permission_args() ++ ["inspect"]
    end
  end

  describe "orchestration mode prompt composition" do
    test "serial pipeline rides developer instructions without a persona" do
      spec = Provider.command("inspect", persona_opts(orchestration_pattern: :serial_pipeline))
      instructions = Stateagent.Agent.OrchestrationMode.instructions(:serial_pipeline)

      assert "developer_instructions=#{inspect(instructions)}" in spec.args
    end
  end

  defp persona_permission_args,
    do: ["--sandbox", "workspace-write", "-c", "approval_policy=\"on-request\""]

  defp persona_opts(overrides) do
    Keyword.merge(
      [
        session_id: "codex-persona",
        workspace: %Workspace{
          kind: :temporary,
          path: System.tmp_dir!(),
          project_id: nil,
          session_id: "codex-persona"
        },
        model: "gpt-5.4",
        selection_permission_args: [
          "--sandbox",
          "workspace-write",
          "-c",
          "approval_policy=\"on-request\""
        ]
      ],
      overrides
    )
  end

  defp persona(composition, prompt) do
    %{
      "schema_version" => 1,
      "id" => 7,
      "name" => "Test persona",
      "description" => nil,
      "prompt" => prompt,
      "composition" => composition,
      "tool_allowlist" => [],
      "permission_mode_id" => nil
    }
  end

  defp opts(session_id, correlation_id, extra \\ []) do
    lines =
      Keyword.get(extra, :codex_stub_lines, [
        ~s({"type":"thread.started","thread_id":"thread-1"}),
        ~s({"type":"item.completed","item":{"id":"msg-1","type":"agent_message","text":"done"}}),
        ~s({"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":2}})
      ])

    Process.put(:command_stub_test_pid, self())
    Process.put(:command_stub_lines, lines)
    Process.put(:command_stub_result, Keyword.get(extra, :codex_stub_result, {:ok, 0}))

    Keyword.merge(
      [
        session_id: session_id,
        causation_id: Ecto.UUID.generate(),
        correlation_id: correlation_id,
        runner_id: "codex",
        workspace: %Workspace{
          kind: :temporary,
          path: System.tmp_dir!(),
          project_id: nil,
          session_id: session_id
        },
        command_runner: CommandStub,
        selections:
          RunnerSelectionPolicy.build(
            "codex",
            "gpt-5.4",
            %{sandbox: "workspace-write", approval_policy: "on-request"}
          )
      ],
      extra
    )
  end

  defp legacy_tool_events(item) do
    now = DateTime.utc_now()

    [
      %Events.Event{type: "tool.call", payload: %{"wire" => %{"item" => item}}, at: now},
      %Events.Event{type: "tool.result", payload: %{"wire" => %{"item" => item}}, at: now}
    ]
  end

  defp normalized_tool_events(item, name, input, content, error?) do
    now = DateTime.utc_now()

    [
      %Events.Event{
        type: "tool.call",
        payload: %{"id" => item["id"], "name" => name, "input" => input},
        at: now
      },
      %Events.Event{
        type: "tool.result",
        payload: %{"tool_use_id" => item["id"], "content" => content, "is_error" => error?},
        at: now
      }
    ]
  end

  defp transcript_tool_shape(tool) do
    tool
    |> Map.take([:kind, :name, :input, :tool_use_id])
    |> Map.put(:result, Map.take(tool.result, [:content, :is_error]))
  end
end
