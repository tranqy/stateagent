defmodule Stateagent.ApplicationTest do
  use ExUnit.Case, async: true

  test "tool tasks outlive the sessions that have to stop them" do
    # which_children lists the last started child first, which is shutdown order.
    shutdown_order =
      for {id, _pid, _type, _modules} <- Supervisor.which_children(Stateagent.Supervisor), do: id

    sessions = Enum.find_index(shutdown_order, &(&1 == Stateagent.SessionSupervisor))
    tool_tasks = Enum.find_index(shutdown_order, &(&1 == Stateagent.ToolTaskSupervisor))

    assert sessions < tool_tasks
  end
end
