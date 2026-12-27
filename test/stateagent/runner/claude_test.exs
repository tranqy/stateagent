defmodule Stateagent.Test.ClaudeCommand do
  @moduledoc false

  @behaviour Stateagent.Runner.Command

  @impl true
  def run(spec, on_line) do
    send(Process.get(:claude_test_pid), {:claude_command, spec})

    Process.get(:claude_lines, [])
    |> Enum.each(on_line)

    {:ok, Process.get(:claude_exit_status, 0)}
  end
end

defmodule Stateagent.Runner.ClaudeTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Events
  alias Stateagent.Runner.Claude
  alias Stateagent.Runner.Claude.Provider
  alias Stateagent.Test.RunnerSelectionPolicy
  alias Stateagent.Workspaces.Workspace

  setup do
    Process.put(:claude_test_pid, self())

    on_exit(fn ->
      Process.delete(:claude_test_pid)
      Process.delete(:claude_lines)
      Process.delete(:claude_exit_status)
    end)

    :ok
  end

  test "builds documented first-turn and resume commands" do
    workspace = workspace("stateagent-session")

    opts = [
      session_id: "stateagent-session",
      selections: RunnerSelectionPolicy.build("claude", "sonnet", "plan"),
      max_turns: 4,
      workspace: workspace
    ]

    {:ok, opts} = Provider.bind_selections(opts)

    first = Provider.command("hello", opts)
    resumed = Provider.continue_command("claude-session", "again", opts)

    assert first.executable == "claude"
    assert first.cd == workspace.path
    assert resumed.cd == workspace.path

    assert first.args ==
             ~w(-p hello --output-format stream-json --verbose --model sonnet --permission-mode plan --max-turns 4)

    assert resumed.args ==
             ~w(-p again --output-format stream-json --verbose --resume claude-session --model sonnet --permission-mode plan --max-turns 4)
  end

  test "captures every line raw and conservatively normalizes a successful turn" do
    session_id = "claude-success-#{System.unique_integer([:positive])}"

    lines = [
      json_line(%{"type" => "system", "subtype" => "init", "session_id" => "claude-1"}),
      json_line(%{
        "type" => "assistant",
        "session_id" => "claude-1",
        "message" => %{
          "role" => "assistant",
          "content" => [
            %{"type" => "text", "text" => "I will inspect it."},
            %{
              "type" => "tool_use",
              "id" => "tool-1",
              "name" => "Read",
              "input" => %{"file_path" => "mix.exs"}
            }
          ]
        }
      }),
      json_line(%{
        "type" => "user",
        "session_id" => "claude-1",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "tool-1",
              "content" => "defmodule Stateagent.MixProject"
            }
          ]
        }
      }),
      json_line(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "result" => "Done",
        "session_id" => "claude-1"
      })
    ]

    Process.put(:claude_lines, lines)

    assert {:ok, result} =
             Claude.first_turn("inspect",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               causation_id: Ecto.UUID.generate(),
               correlation_id: Ecto.UUID.generate(),
               runner_id: "claude",
               selections: selections()
             )

    assert result.runner_state == "claude-1"
    assert result.final_text == "Done"
    assert_receive {:claude_command, %{args: ["-p", "inspect" | _], cd: cd}}
    assert cd == workspace(session_id).path

    events = Events.list_session(session_id)
    assert Enum.count(events, &(&1.type == "runner.raw")) == length(lines)

    assert Enum.map(events, & &1.type) ==
             ~w(turn.started llm.request runner.raw runner.raw llm.response tool.call runner.raw tool.result runner.raw turn.completed)

    refute Enum.any?(events, &String.starts_with?(&1.type, "workspace."))

    assert events
           |> Enum.filter(&(&1.type == "runner.raw"))
           |> Enum.map(& &1.payload["raw"]) == lines
  end

  test "returns a recoverable continuation handle for max-turns results" do
    session_id = "claude-budget-#{System.unique_integer([:positive])}"

    Process.put(:claude_lines, [
      json_line(%{
        "type" => "result",
        "subtype" => "error_max_turns",
        "is_error" => true,
        "session_id" => "claude-resume"
      })
    ])

    assert {:error, :max_turns_exceeded, "claude-resume"} =
             Claude.first_turn("loop",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    assert Enum.map(Events.list_session(session_id), & &1.type) ==
             ~w(turn.started llm.request runner.raw error turn.completed)
  end

  test "continuation keeps the harness workspace and opaque Claude handle" do
    session_id = "claude-continue-#{System.unique_integer([:positive])}"

    Process.put(:claude_lines, [
      json_line(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "result" => "continued",
        "session_id" => "claude-existing"
      })
    ])

    assert {:ok, result} =
             Claude.continue_turn("claude-existing", "again",
               session_id: session_id,
               turn: 2,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    assert_receive {:claude_command, %{args: args, cd: cd}}

    assert args ==
             ~w(-p again --output-format stream-json --verbose --resume claude-existing --model claude-sonnet-4-5-20250929 --permission-mode plan)

    assert cd == workspace(session_id).path
    assert result.runner_state == "claude-existing"
    assert result.turn == 2

    refute Enum.any?(Events.list_session(session_id), &String.starts_with?(&1.type, "workspace."))
  end

  test "treats an is_error result as failure even when its subtype is success" do
    session_id = "claude-error-#{System.unique_integer([:positive])}"

    lines = [
      json_line(%{
        "type" => "assistant",
        "error" => "authentication_failed",
        "session_id" => "claude-resume",
        "message" => %{"role" => "assistant", "content" => []}
      }),
      json_line(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => true,
        "terminal_reason" => "api_error",
        "result" => "Failed to authenticate: OAuth session expired and could not be refreshed",
        "session_id" => "claude-resume"
      })
    ]

    Process.put(:claude_lines, lines)

    assert {:error,
            {:claude_error,
             %{
               code: "authentication_failed",
               status: "api_error",
               message: "Failed to authenticate: OAuth session expired and could not be refreshed"
             }}, "claude-resume"} =
             Claude.first_turn("fail",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    events = Events.list_session(session_id)

    assert Enum.map(events, & &1.type) ==
             ~w(turn.started llm.request runner.raw runner.raw error)

    assert events |> Enum.filter(&(&1.type == "runner.raw")) |> Enum.map(& &1.payload["raw"]) ==
             lines

    assert List.last(events).payload["reason"] == %{
             "kind" => "claude_error",
             "code" => "authentication_failed",
             "status" => "api_error",
             "message" =>
               "Failed to authenticate: OAuth session expired and could not be refreshed"
           }

    [_, last_raw] = Enum.filter(events, &(&1.type == "runner.raw"))
    assert List.last(events).causation_id == last_raw.event_id
  end

  test "an explicit non-error success remains successful after assistant status metadata" do
    session_id = "claude-explicit-success-#{System.unique_integer([:positive])}"

    Process.put(:claude_lines, [
      json_line(%{
        "type" => "assistant",
        "error" => "authentication_failed",
        "session_id" => "claude-success",
        "message" => %{"role" => "assistant", "content" => []}
      }),
      json_line(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "result" => "Done",
        "session_id" => "claude-success"
      })
    ])

    assert {:ok, %{final_text: "Done", runner_state: "claude-success"}} =
             Claude.first_turn("succeed",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    assert Events.list_session(session_id) |> List.last() |> Map.fetch!(:type) ==
             "turn.completed"
  end

  test "a nonzero command exit status fails the turn even with a success result" do
    session_id = "claude-exit-status-#{System.unique_integer([:positive])}"

    Process.put(:claude_exit_status, 3)

    Process.put(:claude_lines, [
      json_line(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "result" => "Done",
        "session_id" => "claude-1"
      })
    ])

    # The CLI printed a success result but exited nonzero (crash on shutdown,
    # OOM kill, wrapper failure): the exit status wins, and the continuation
    # handle is nil — the printed session id is not offered for resume.
    assert {:error, {:exit_status, 3}, nil} =
             Claude.first_turn("succeed then die",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    events = Events.list_session(session_id)

    assert Enum.map(events, & &1.type) ==
             ~w(turn.started llm.request runner.raw error)

    assert List.last(events).payload["reason"] == "{:exit_status, 3}"
  end

  test "terminal error messages never copy arbitrary result secrets into normalized errors" do
    session_id = "claude-redacted-error-#{System.unique_integer([:positive])}"

    Process.put(:claude_lines, [
      json_line(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => true,
        "terminal_reason" => "api_error",
        "result" => "request failed with token sk-do-not-persist",
        "session_id" => "claude-resume"
      })
    ])

    assert {:error,
            {:claude_error,
             %{
               code: "api_error",
               status: "api_error",
               message: "Claude reported api_error (api_error)"
             }}, "claude-resume"} =
             Claude.first_turn("fail safely",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    error = Events.list_session(session_id) |> List.last()
    refute inspect(error.payload) =~ "sk-do-not-persist"
  end

  test "malformed output remains observable and a missing result is terminal" do
    session_id = "claude-malformed-#{System.unique_integer([:positive])}"
    Process.put(:claude_lines, ["not json\n"])

    assert {:error, {:missing_result, 0, 1}} =
             Claude.first_turn("hello",
               session_id: session_id,
               workspace: workspace(session_id),
               command_runner: Stateagent.Test.ClaudeCommand,
               selections: selections()
             )

    assert [_, _, raw, error] = Events.list_session(session_id)
    assert raw.type == "runner.raw"
    assert raw.payload["raw"] == "not json\n"
    assert error.type == "error"
  end

  test "an invalid workspace cwd becomes an observable command error" do
    session_id = "claude-invalid-cwd-#{System.unique_integer([:positive])}"
    missing = Path.join(System.tmp_dir!(), "missing-#{Ecto.UUID.generate()}")

    assert {:error, {:command_error, {:invalid_working_directory, ^missing, :enoent}}} =
             Claude.first_turn("hello",
               session_id: session_id,
               workspace: %Workspace{
                 kind: :temporary,
                 path: missing,
                 project_id: nil,
                 session_id: session_id
               },
               claude_executable: "true",
               selections: selections()
             )

    assert Events.list_session(session_id) |> List.last() |> Map.fetch!(:type) == "error"
  end

  test "rejects all raw arguments under a bound policy before launching Claude" do
    raw_argument_variants = [
      ["--dangerously-skip-permissions"],
      ["--fallback-model", "opaque-model"],
      ["--fallback-model=opaque-model"],
      ["--settings", "opaque-settings"],
      ["--settings=opaque-settings"],
      ["--add-dir", "opaque-directory"],
      ["--add-dir=opaque-directory"]
    ]

    for claude_args <- raw_argument_variants do
      session_id = "claude-conflict-#{System.unique_integer([:positive])}"

      assert {:error, {:selection_raw_arguments_forbidden, "claude"}} =
               Claude.first_turn("do not launch",
                 session_id: session_id,
                 workspace: workspace(session_id),
                 command_runner: Stateagent.Test.ClaudeCommand,
                 selections: selections(),
                 claude_args: claude_args
               )

      refute_receive {:claude_command, _}

      assert [%{type: "error", payload: %{"reason" => ":selection_policy_rejected"}}] =
               Events.list_session(session_id)
    end
  end

  test "keeps legacy direct command debug arguments when no policy is bound" do
    spec =
      Provider.command("inspect",
        session_id: "legacy-claude",
        workspace: workspace("legacy-claude"),
        claude_args: ["--debug"]
      )

    assert List.ends_with?(spec.args, ["--debug"])
  end

  describe "persona snapshot injection" do
    test ":layer appends after the runner default via --append-system-prompt" do
      spec =
        Provider.command("hello", claude_opts(persona_snapshot: persona("layer", "Be terse.")))

      assert spec.args ==
               ~w(-p hello --output-format stream-json --verbose) ++
                 ["--append-system-prompt", "Be terse."]
    end

    test ":replace takes the resolved slot via --system-prompt" do
      spec =
        Provider.command(
          "hello",
          claude_opts(persona_snapshot: persona("replace", "You are someone else."))
        )

      assert spec.args ==
               ~w(-p hello --output-format stream-json --verbose) ++
                 ["--system-prompt", "You are someone else."]
    end

    test "the persona rides resume invocations too" do
      spec =
        Provider.continue_command(
          "claude-session",
          "again",
          claude_opts(persona_snapshot: persona("layer", "Be terse."))
        )

      assert List.ends_with?(spec.args, ["--append-system-prompt", "Be terse."])
    end

    test "a per-call system override outranks the persona" do
      spec =
        Provider.command(
          "hello",
          claude_opts(
            system: "custom",
            persona_snapshot: persona("replace", "You are someone else.")
          )
        )

      assert spec.args ==
               ~w(-p hello --output-format stream-json --verbose) ++ ["--system-prompt", "custom"]
    end
  end

  describe "orchestration mode prompt composition" do
    test "prompt feeder rides the append-system-prompt channel" do
      spec = Provider.command("hello", claude_opts(orchestration_pattern: :prompt_feeder))

      assert List.ends_with?(spec.args, [
               "--append-system-prompt",
               Stateagent.Agent.OrchestrationMode.instructions(:prompt_feeder)
             ])
    end

    test "mode instructions follow a layered persona" do
      spec =
        Provider.command(
          "hello",
          claude_opts(
            orchestration_pattern: :serial_pipeline,
            persona_snapshot: persona("layer", "Coordinate carefully.")
          )
        )

      expected =
        "Coordinate carefully.\n\n" <>
          Stateagent.Agent.OrchestrationMode.instructions(:serial_pipeline)

      assert List.ends_with?(spec.args, ["--append-system-prompt", expected])
    end
  end

  defp claude_opts(overrides) do
    Keyword.merge(
      [session_id: "claude-persona", workspace: workspace("claude-persona")],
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

  defp json_line(value), do: Jason.encode!(value) <> "\n"

  defp selections,
    do: RunnerSelectionPolicy.build("claude", "claude-sonnet-4-5-20250929", "plan")

  defp workspace(session_id) do
    %Workspace{kind: :temporary, path: System.tmp_dir!(), project_id: nil, session_id: session_id}
  end
end
