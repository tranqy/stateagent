defmodule Stateagent.Agent.ContextStrategyTest do
  use ExUnit.Case, async: true

  alias Stateagent.Agent.ContextStrategy

  test "normalizes only positive recent-turn limits" do
    assert {:ok, 2} = ContextStrategy.normalize_recent_turn_limit(nil)
    assert {:ok, 5} = ContextStrategy.normalize_recent_turn_limit(5)

    assert {:error, {:invalid_context_recent_turns, 0}} =
             ContextStrategy.normalize_recent_turn_limit(0)

    assert {:error, {:invalid_context_recent_turns, "5"}} =
             ContextStrategy.normalize_recent_turn_limit("5")
  end

  test "restores the latest durable recent-turn limit and defaults legacy sessions" do
    events = [
      %{type: "session.started", payload: %{"context_recent_turns" => 5}},
      %{type: "session.started", payload: %{"resumed" => true, "context_recent_turns" => 5}}
    ]

    assert ContextStrategy.load_recent_turn_limit(events) == 5
    assert ContextStrategy.load_recent_turn_limit([%{type: "session.started", payload: %{}}]) == 2
  end
end
