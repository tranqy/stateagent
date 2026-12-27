defmodule Stateagent.Agent.LoopTest.ContextProbeTool do
  @moduledoc """
  Test-only tool that reports the execution-context keys the loop hands it —
  used to pin the session-start knob plumbing (`:orchestration_pattern`,
  `:persona_snapshot`) beside the delegation keys.
  """

  @behaviour Stateagent.Tool

  @impl true
  def name, do: "context_probe"

  @impl true
  def description, do: "Reports its execution context. Test fixture for knob plumbing."

  @impl true
  def parameters, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def requires_approval?, do: false

  @impl true
  def run(_input, context) do
    {:ok,
     Jason.encode!(%{
       "orchestration_pattern" => Keyword.get(context, :orchestration_pattern),
       "persona_snapshot" => Keyword.get(context, :persona_snapshot),
       "delegation_limits" => Keyword.get(context, :delegation_limits)
     })}
  end
end
