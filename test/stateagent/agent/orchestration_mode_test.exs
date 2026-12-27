defmodule Stateagent.Agent.OrchestrationModeTest do
  use ExUnit.Case, async: true

  alias Stateagent.Agent.OrchestrationMode

  describe "prompt composition" do
    test "autonomous delegator leaves the prompt unchanged" do
      assert OrchestrationMode.compose("base", :autonomous_delegator) == "base"
    end

    test "serial pipeline appends the staged fail-fast contract" do
      prompt = OrchestrationMode.compose("base", :serial_pipeline)

      assert String.starts_with?(prompt, "base\n\nOrchestration mode: serial pipeline")
      assert prompt =~ "Run exactly one stage at a time"
      assert prompt =~ "bounded result"
      assert prompt =~ "next stage's objective"
      assert prompt =~ "FAIL FAST"
      assert prompt =~ "Do not dispatch any remaining stages"
    end

    test "prompt feeder appends the one-shot relay contract" do
      prompt = OrchestrationMode.compose("base", :prompt_feeder)

      assert String.starts_with?(prompt, "base\n\nOrchestration mode: prompt feeder")
      assert prompt =~ "exact operator message verbatim"
      assert prompt =~ "one one-shot child"
      assert prompt =~ "bounded relevant context"
      assert prompt =~ "Do not retry"
      assert prompt =~ "child terminal -> report -> idle"
      assert prompt =~ "reserved local meta-command"
    end

    test "a disabled system prompt stays disabled" do
      assert OrchestrationMode.compose(nil, :prompt_feeder) == nil
    end
  end

  describe "delegation budget defaults" do
    test "serial pipeline defaults max_budget to the declared stage count" do
      assert OrchestrationMode.delegation_limits(:serial_pipeline, %{}, 4) == %{max_budget: 4}
    end

    test "an operator-configured max_budget remains authoritative" do
      assert OrchestrationMode.delegation_limits(
               :serial_pipeline,
               %{max_budget: 2, max_depth: 1},
               4
             ) == %{max_budget: 2, max_depth: 1}

      assert OrchestrationMode.delegation_limits(
               :serial_pipeline,
               %{"max_budget" => 2},
               4
             ) == %{"max_budget" => 2}
    end

    test "undeclared stages and other modes preserve the existing defaults" do
      assert OrchestrationMode.delegation_limits(:serial_pipeline, %{}, nil) == %{}
      assert OrchestrationMode.delegation_limits(:prompt_feeder, %{}, 7) == %{}
      assert OrchestrationMode.delegation_limits(:autonomous_delegator, %{}, 7) == %{}
    end
  end
end
