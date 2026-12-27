defmodule Stateagent.Agent.LoopTest.CrashingTool do
  @moduledoc """
  Test-only tool whose `run/2` always raises. Exercises the loop's crash
  synthesis (`tool_crashed`) now that fail-closed validation keeps the real
  tools from ever raising on bad input.
  """

  @behaviour Stateagent.Tool

  @impl true
  def name, do: "crash_probe"

  @impl true
  def description, do: "Always raises. Test fixture for crash synthesis."

  @impl true
  def parameters, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def requires_approval?, do: false

  @impl true
  def run(_input, _context), do: raise("probe exploded")
end
