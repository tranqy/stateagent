defmodule Stateagent.Agent.SystemPromptTest do
  # async: false — the resolve/2 tests mutate the :system_prompt app env.
  use ExUnit.Case, async: false

  alias Stateagent.Agent.SystemPrompt
  alias Stateagent.Tools

  @cwd "/workspace/system-prompt-test"

  describe "default/1" do
    test "is the parts, in order, joined by blank lines" do
      assert SystemPrompt.default(cwd: @cwd) ==
               Enum.join(
                 [
                   SystemPrompt.identity(),
                   SystemPrompt.environment(cwd: @cwd),
                   SystemPrompt.tool_guidance(),
                   SystemPrompt.behavioral_rules(),
                   SystemPrompt.turn_budget()
                 ],
                 "\n\n"
               )
    end

    test "forwards context to the environment and turn-budget parts" do
      prompt = SystemPrompt.default(cwd: "/tmp/somewhere", max_turns: 7)
      assert prompt =~ "Working directory: /tmp/somewhere"
      assert prompt =~ "at most 7 LLM round-trips"
    end
  end

  describe "parts" do
    test "identity names the agent and the observable harness" do
      assert SystemPrompt.identity() =~ "stateagent"
      assert SystemPrompt.identity() =~ "event log"
    end

    test "environment computes cwd, OS, and date per call" do
      env = SystemPrompt.environment(cwd: @cwd)
      assert env =~ "Working directory: #{@cwd}"
      assert env =~ "Today's date: #{Date.utc_today()}"
      assert env =~ "Operating system: "
    end

    test "environment facts are overridable via context" do
      env = SystemPrompt.environment(cwd: "/x", os: "unix/test", date: ~D[2026-01-02])
      assert env =~ "Working directory: /x"
      assert env =~ "Operating system: unix/test"
      assert env =~ "Today's date: 2026-01-02"
    end

    test "tool guidance lists every registered tool and covers the gate and truncation" do
      guidance = SystemPrompt.tool_guidance()

      for name <- Tools.names() do
        assert guidance =~ name
      end

      assert guidance =~ "operator approval"
      assert guidance =~ "truncated"
    end

    test "behavioral rules cover stopping, retry loops, and the transcript UI" do
      rules = SystemPrompt.behavioral_rules()
      assert rules =~ "then stop"
      assert rules =~ "retrying in a loop"
      assert rules =~ "transcript UI"
    end

    test "turn budget carries max_turns from context (loop default otherwise)" do
      assert SystemPrompt.turn_budget() =~ "at most 25 LLM round-trips"
      assert SystemPrompt.turn_budget(max_turns: 2) =~ "at most 2 LLM round-trips"
    end
  end

  describe "resolve/2 precedence" do
    test "a per-call string wins outright" do
      assert SystemPrompt.resolve(system: "custom") == "custom"
    end

    test "system: false disables the system message" do
      assert SystemPrompt.resolve(system: false) == nil
    end

    test "absent (or nil) falls back to the assembled default" do
      assert SystemPrompt.resolve([], cwd: @cwd) == SystemPrompt.default(cwd: @cwd)

      assert SystemPrompt.resolve([system: nil], cwd: @cwd, max_turns: 4) =~
               "at most 4 LLM round-trips"
    end

    test "the :system_prompt config override beats the default but loses to per-call opts" do
      Application.put_env(:stateagent, :system_prompt, "static override")
      on_exit(fn -> Application.delete_env(:stateagent, :system_prompt) end)

      assert SystemPrompt.resolve([], cwd: @cwd) == "static override"
      assert SystemPrompt.resolve(system: "per-call") == "per-call"
      assert SystemPrompt.resolve(system: false) == nil
    end
  end

  describe "persona snapshot injection" do
    test ":layer appends after the runner default" do
      opts = [persona_snapshot: persona_snapshot("layer", "Be terse.")]

      assert SystemPrompt.resolve(opts, cwd: @cwd) ==
               SystemPrompt.default(cwd: @cwd) <> "\n\n" <> "Be terse."
    end

    test ":layer appends after the :system_prompt config override too" do
      Application.put_env(:stateagent, :system_prompt, "static override")
      on_exit(fn -> Application.delete_env(:stateagent, :system_prompt) end)

      assert SystemPrompt.resolve(persona_snapshot: persona_snapshot("layer", "Be terse.")) ==
               "static override\n\nBe terse."
    end

    test ":replace takes the resolved slot" do
      Application.put_env(:stateagent, :system_prompt, "static override")
      on_exit(fn -> Application.delete_env(:stateagent, :system_prompt) end)

      opts = [persona_snapshot: persona_snapshot("replace", "You are someone else.")]

      assert SystemPrompt.resolve(opts, cwd: @cwd) == "You are someone else."
    end

    test "a per-call system override outranks the persona" do
      opts = [
        system: "custom",
        persona_snapshot: persona_snapshot("replace", "You are someone else.")
      ]

      assert SystemPrompt.resolve(opts) == "custom"
    end

    test "system: false disables the system message even with a persona" do
      opts = [system: false, persona_snapshot: persona_snapshot("layer", "Be terse.")]
      assert SystemPrompt.resolve(opts) == nil
    end

    test "no persona (or a snapshot without full text) leaves the default untouched" do
      assert SystemPrompt.resolve([persona_snapshot: nil], cwd: @cwd) ==
               SystemPrompt.default(cwd: @cwd)

      blank = persona_snapshot("layer", "   ")

      assert SystemPrompt.resolve([persona_snapshot: blank], cwd: @cwd) ==
               SystemPrompt.default(cwd: @cwd)
    end
  end

  describe "orchestration mode composition" do
    test "serial pipeline instructions follow the resolved persona prompt" do
      opts = [
        orchestration_pattern: :serial_pipeline,
        persona_snapshot: persona_snapshot("replace", "You are a pipeline coordinator.")
      ]

      prompt = SystemPrompt.resolve(opts, cwd: @cwd)

      assert String.starts_with?(prompt, "You are a pipeline coordinator.\n\n")
      assert prompt =~ "Orchestration mode: serial pipeline"
    end

    test "prompt feeder instructions preserve explicit system precedence" do
      opts = [orchestration_pattern: :prompt_feeder, system: "custom"]
      assert SystemPrompt.resolve(opts, cwd: @cwd) == "custom"
    end
  end

  defp persona_snapshot(composition, prompt) do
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
end
