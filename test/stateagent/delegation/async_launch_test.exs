defmodule Stateagent.Delegation.AsyncLaunchTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity, Lifecycle}
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  test "launch runs off the lifecycle call path: reserve/commit stay responsive while it starts" do
    test_pid = self()
    attempts = :counters.new(1, [:atomics])

    # First lookup parks until released — standing in for the ~seconds of
    # runner capability probing that Agent.start_session performs.
    parked_lookup = fn _id ->
      if :counters.get(attempts, 1) == 0 do
        :counters.add(attempts, 1, 1)
        send(test_pid, {:launch_parked, self()})

        receive do
          :proceed -> :ok
        end
      end

      {:ok, DelegationStubRunner}
    end

    parent = "parked-parent-#{Ecto.UUID.generate()}"

    limits = %{
      tree_id: "parked-tree-#{Ecto.UUID.generate()}",
      depth: 0,
      max_depth: 2,
      max_budget: 2
    }

    ctx = context(parent, limits) |> Keyword.put(:delegation_runner_lookup, parked_lookup)

    launch_task = Task.async(fn -> Delegation.run(request("parked"), ctx) end)
    assert_receive {:launch_parked, parked_pid}, 5_000

    # While the launch is parked inside its task, the lifecycle must still
    # answer other commands — previously a slow launch blocked the whole
    # node (reserve/cancel/decide cascading :timeout exits).
    other = "parked-other-#{Ecto.UUID.generate()}"
    other_limits = %{limits | tree_id: "other-tree-#{Ecto.UUID.generate()}"}

    assert {:ok, encoded} =
             Delegation.run(request("unblocked"), context(other, other_limits))

    assert %{"ok" => true} = Jason.decode!(encoded)

    send(parked_pid, :proceed)
    assert {:ok, parked_encoded} = Task.await(launch_task)
    decoded = Jason.decode!(parked_encoded)
    assert %{"ok" => true} = decoded
    # The reply reflects the child's state at reply time; the fast stub
    # turn may already be completed.
    assert decoded["child"]["status"] in ["running", "completed"]

    # The children keep running in the background; let them reach their
    # terminal state and go idle so no session write lands after the
    # sandbox owner exits.
    assert_eventually(parent, fn node -> node.status == :completed end)
    assert_eventually(other, fn node -> node.status == :completed end)

    child_id = Jason.decode!(parked_encoded)["child"]["session_id"]
    other_child_id = Jason.decode!(encoded)["child"]["session_id"]

    assert :ok = Stateagent.Agent.await_idle(child_id, 5_000)
    assert :ok = Stateagent.Agent.close(child_id)
    assert :ok = Stateagent.Agent.await_idle(other_child_id, 5_000)
    assert :ok = Stateagent.Agent.close(other_child_id)
  end

  test "a concurrent launch of the same delegation reports :launch_in_progress instead of double-starting" do
    test_pid = self()

    parked_lookup = fn _id ->
      send(test_pid, {:lookup_called, self()})

      receive do
        :proceed -> {:ok, DelegationStubRunner}
      end
    end

    parent = "double-parent-#{Ecto.UUID.generate()}"

    context = %{
      session_id: parent,
      delegation_id: "double-delegation-#{Ecto.UUID.generate()}",
      causation_id: Ecto.UUID.generate(),
      correlation_id: Ecto.UUID.generate()
    }

    selection = %{harness_id: "claude", model_id: "claude/stub"}

    first =
      Task.async(fn ->
        Lifecycle.launch(context, selection,
          runner_lookup: parked_lookup,
          test_pid: self()
        )
      end)

    assert_receive {:lookup_called, parked_pid}, 5_000

    assert {:error, :launch_in_progress} =
             Lifecycle.launch(context, selection,
               runner_lookup: fn _ -> {:ok, DelegationStubRunner} end,
               test_pid: self()
             )

    send(parked_pid, :proceed)
    assert {:ok, _child} = Task.await(first)

    # A direct launch has no delegation.requested event to fold, but the
    # child session id is deterministic: settle it before the sandbox
    # owner exits.
    child_id = "delegation-" <> context.delegation_id
    assert :ok = Stateagent.Agent.await_idle(child_id, 5_000)
    assert :ok = Stateagent.Agent.close(child_id)
  end

  test "a crashing launch task is reported as a failed delegation, not a lifecycle crash" do
    parent = "crash-parent-#{Ecto.UUID.generate()}"

    limits = %{
      tree_id: "crash-tree-#{Ecto.UUID.generate()}",
      depth: 0,
      max_depth: 2,
      max_budget: 2
    }

    # The lookup runs twice: once in the delegation tool (classification, in
    # the test process) and once inside the launch task. Only the latter
    # raises, so the launch task itself crashes and the DOWN path reports it.
    test_pid = self()

    ctx =
      context(parent, limits)
      |> Keyword.put(:delegation_runner_lookup, fn _ ->
        if self() == test_pid do
          {:ok, DelegationStubRunner}
        else
          raise "probe exploded"
        end
      end)

    assert {:error, encoded} = Delegation.run(request("crash"), ctx)
    assert Jason.decode!(encoded)["code"] == "routing_failure"

    failed =
      parent
      |> Stateagent.Events.list_session()
      |> Enum.find(&(&1.type == "delegation.failed"))

    assert failed
    assert failed.payload["reason"] =~ "probe exploded"
    assert failed.payload["retry"] == "explicit_new_delegation_required"
  end

  defp only_node(session) do
    [node] =
      session
      |> Stateagent.Events.list_session()
      |> Stateagent.Delegation.Events.fold()
      |> Map.fetch!(:delegations)
      |> Map.values()

    node
  end

  defp assert_eventually(session, predicate, attempts \\ 100)

  defp assert_eventually(_session, _predicate, 0),
    do: flunk("delegation did not reach expected state")

  defp assert_eventually(session, predicate, attempts) do
    node = only_node(session)

    if predicate.(node) do
      :ok
    else
      _ = :sys.get_state(Lifecycle)
      assert_eventually(session, predicate, attempts - 1)
    end
  end

  defp request(objective),
    do: %{
      "objective" => objective,
      "context" => "repository",
      "constraints" => "bounded",
      "expected_output" => "result",
      "routing_requirements" => %{},
      "harness_id" => "claude",
      "model_id" => "claude/stub"
    }

  defp context(session, limits) do
    {:ok, identity} = HarnessIdentity.new(id: "claude", kind: :external, label: "Claude")
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: :available)

    [
      session_id: session,
      test_pid: self(),
      delegation_limits: limits,
      delegation_profiles: [profile],
      delegation_models: %{"claude" => ["claude/stub"]},
      delegation_runner_lookup: fn "claude" -> {:ok, DelegationStubRunner} end
    ]
  end
end
