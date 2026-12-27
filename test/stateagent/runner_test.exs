defmodule Stateagent.RunnerTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent
  alias Stateagent.Runner
  alias Stateagent.Runner.Native
  alias Stateagent.Test.OpaqueRunner

  test "native runner implements the complete runner contract" do
    assert Code.ensure_loaded?(Native)
    callbacks = Runner.behaviour_info(:callbacks)

    assert {:first_turn, 2} in callbacks
    assert {:continue_turn, 3} in callbacks
    assert {:recoverable?, 1} in callbacks
    assert {:capabilities, 1} in callbacks
    assert Enum.all?(callbacks, fn {name, arity} -> function_exported?(Native, name, arity) end)
  end

  test "runner and harness event ownership is explicit and disjoint" do
    runner_types = Runner.runner_event_types()
    harness_types = Runner.harness_event_types()

    assert MapSet.disjoint?(MapSet.new(runner_types), MapSet.new(harness_types))
    assert Enum.all?(runner_types, &(Runner.owner(&1) == :runner))
    assert Enum.all?(harness_types, &(Runner.owner(&1) == :harness))
    assert Runner.owner("workspace.resolved") == :harness
    assert Runner.owner("workspace.failed") == :harness
    assert Runner.owner("provider.native.debug") == :unknown
  end

  test "session treats runner continuation state as opaque and uses runner recoverability" do
    assert {:ok, session_id} =
             Agent.start_session("hello", runner: OpaqueRunner, test_pid: self())

    assert_receive {:opaque_first_turn, "hello", {:opaque, _ref, ["hello"]} = opaque}
    await_idle(session_id)
    assert :sys.get_state(Agent.whereis(session_id)).runner_state == opaque

    assert :ok = Agent.send_message(session_id, "recover")
    assert_receive {:opaque_continuation, ^opaque, "recover"}
    await_idle(session_id)

    assert {:recovered, ^opaque, "recover"} =
             :sys.get_state(Agent.whereis(session_id)).runner_state

    assert :ok = Agent.close(session_id)
  end

  test "native runner classifies only its round-budget error as recoverable" do
    assert Native.recoverable?(:max_turns_exceeded)
    refute Native.recoverable?(:api_error)
  end

  defp await_idle(session_id, attempts \\ 200) do
    state = :sys.get_state(Agent.whereis(session_id))

    if state.task == nil do
      :ok
    else
      assert attempts > 0

      receive do
      after
        5 -> await_idle(session_id, attempts - 1)
      end
    end
  end
end
