defmodule Stateagent.Delegation.RecursiveLimitsTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent.Session
  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity, Lifecycle}
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  test "child inherits immutable depth and shared tree budget" do
    tree = "tree-#{Ecto.UUID.generate()}"
    parent = "parent-#{Ecto.UUID.generate()}"
    limits = %{tree_id: tree, depth: 0, max_depth: 3, max_budget: 2}

    assert {:ok, encoded} = Delegation.run(request("root"), context(parent, limits))
    root_id = Jason.decode!(encoded)["delegation_id"]
    child_id = "delegation-" <> root_id
    child_state = :sys.get_state(Session.whereis(child_id))

    assert child_state.opts[:delegation_limits] == %{
             tree_id: tree,
             depth: 1,
             max_depth: 3,
             max_budget: 2,
             parent_delegation_id: root_id
           }

    assert [_profile] = child_state.opts[:delegation_profiles]
    assert child_state.opts[:delegation_models] == %{"claude" => ["claude/stub"]}

    child_context =
      context(child_id, child_state.opts[:delegation_limits])
      |> Keyword.put(:workspace, child_state.workspace)

    assert {:ok, _} = Delegation.run(request("nested"), child_context)

    assert {:error, exhausted} = Delegation.run(request("third"), context(parent, limits))
    assert Jason.decode!(exhausted)["code"] == "delegation_limit"

    assert Stateagent.Events.list_session(parent)
           |> Enum.count(&(&1.type == "delegation.requested")) == 1
  end

  test "depth boundary and forged child context fail before delegation events" do
    parent = "depth-parent-#{Ecto.UUID.generate()}"
    tree = "depth-tree-#{Ecto.UUID.generate()}"
    limits = %{tree_id: tree, depth: 0, max_depth: 1, max_budget: 4}

    assert {:ok, encoded} = Delegation.run(request("root"), context(parent, limits))
    root_id = Jason.decode!(encoded)["delegation_id"]
    child = "delegation-" <> root_id

    inherited = %{
      tree_id: tree,
      depth: 1,
      max_depth: 1,
      max_budget: 4,
      parent_delegation_id: root_id
    }

    assert {:error, depth_error} = Delegation.run(request("too deep"), context(child, inherited))
    assert Jason.decode!(depth_error)["code"] == "delegation_limit"

    assert Stateagent.Events.list_session(child)
           |> Enum.all?(&(&1.type != "delegation.requested"))

    forged = %{inherited | tree_id: "reset-tree", depth: 0, max_depth: 99, max_budget: 99}
    forged_session = "forged-#{Ecto.UUID.generate()}"

    assert {:error, forged_error} =
             Delegation.run(request("reset"), context(forged_session, forged))

    assert Jason.decode!(forged_error)["code"] == "routing_failure"
    assert Stateagent.Events.list_session(forged_session) == []
  end

  test "concurrent siblings serialize the final tree budget unit" do
    tree = "race-tree-#{Ecto.UUID.generate()}"
    limits = %{tree_id: tree, depth: 0, max_depth: 2, max_budget: 1}
    sessions = Enum.map(1..2, &"race-#{&1}-#{Ecto.UUID.generate()}")

    results =
      Task.async_stream(sessions, fn session ->
        {session, Delegation.run(request("race"), context(session, limits))}
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, fn {_session, result} -> match?({:ok, _}, result) end) == 1
    assert Enum.count(results, fn {_session, result} -> match?({:error, _}, result) end) == 1

    {rejected_session, {:error, _}} =
      Enum.find(results, fn {_session, result} -> match?({:error, _}, result) end)

    assert Stateagent.Events.list_session(rejected_session) == []

    assert sessions
           |> Enum.flat_map(&Stateagent.Events.list_session/1)
           |> Enum.count(&(&1.type == "delegation.requested")) == 1
  end

  test "a sibling committed while the ledger is being read still counts" do
    tree = "ledger-race-#{Ecto.UUID.generate()}"
    limits = %{tree_id: tree, depth: 0, max_depth: 2, max_budget: 1}
    late = "ledger-late-#{Ecto.UUID.generate()}"
    sibling = "ledger-sibling-#{Ecto.UUID.generate()}"
    test_pid = self()
    handler = "ledger-race-#{tree}"

    # Runs in the late dispatcher, right after its ledger query returned empty.
    :telemetry.attach(
      handler,
      [:stateagent, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test_pid and query =~ "limits.tree_id" and !Process.put(:sibling_ran, true) do
          send(test_pid, {:sibling, Delegation.run(request("sibling"), context(sibling, limits))})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, encoded} = Delegation.run(request("late"), context(late, limits))
    assert Jason.decode!(encoded)["code"] == "delegation_limit"
    assert_received {:sibling, {:ok, _reply}}
    assert Stateagent.Events.list_session(late) == []
  end

  test "launch failure and cancellation consume units and restart restores consumption" do
    for {label, runner_lookup} <- [
          {"failure", fn _ -> {:error, :launch_failed} end},
          {"cancel", fn _ -> {:ok, DelegationStubRunner} end}
        ] do
      tree = "#{label}-tree-#{Ecto.UUID.generate()}"
      parent = "#{label}-parent-#{Ecto.UUID.generate()}"
      limits = %{tree_id: tree, depth: 0, max_depth: 2, max_budget: 1}
      ctx = Keyword.put(context(parent, limits), :delegation_runner_lookup, runner_lookup)

      case Delegation.run(request(if(label == "cancel", do: "hold:cancel", else: "failure")), ctx) do
        {:ok, encoded} ->
          id = Jason.decode!(encoded)["delegation_id"]
          assert {:ok, %{status: :cancelled}} = Lifecycle.cancel(parent, id)

        {:error, _encoded} ->
          :ok
      end

      :sys.replace_state(Lifecycle, fn state -> %{state | children: %{}, budgets: %{}} end)

      assert {:error, exhausted} = Delegation.run(request("retry"), context(parent, limits))
      assert Jason.decode!(exhausted)["code"] == "delegation_limit"

      assert Enum.count(
               Stateagent.Events.list_session(parent),
               &(&1.type == "delegation.requested")
             ) == 1
    end
  end

  test "narrowed limits propagate to the child and bound the tree fan-out" do
    tree = "narrow-tree-#{Ecto.UUID.generate()}"
    parent = "narrow-parent-#{Ecto.UUID.generate()}"
    ceiling = %{tree_id: tree, depth: 0, max_depth: 3, max_budget: 4}
    ctx = context(parent, ceiling)

    assert {:ok, encoded} =
             Delegation.run(
               request("narrowed") |> Map.merge(%{"max_budget" => 2, "max_depth" => 1}),
               ctx
             )

    root_id = Jason.decode!(encoded)["delegation_id"]
    child_id = "delegation-" <> root_id
    child_state = :sys.get_state(Session.whereis(child_id))

    assert child_state.opts[:delegation_limits] == %{
             tree_id: tree,
             depth: 1,
             max_depth: 1,
             max_budget: 2,
             parent_delegation_id: root_id
           }

    assert {:ok, _} =
             Delegation.run(
               request("sibling") |> Map.merge(%{"max_budget" => 2, "max_depth" => 1}),
               ctx
             )

    assert {:error, exhausted} =
             Delegation.run(
               request("third") |> Map.merge(%{"max_budget" => 2, "max_depth" => 1}),
               ctx
             )

    assert Jason.decode!(exhausted)["code"] == "delegation_limit"
  end

  test "a narrowed subtree cannot be widened by its child" do
    tree = "leaf-tree-#{Ecto.UUID.generate()}"
    parent = "leaf-parent-#{Ecto.UUID.generate()}"
    ceiling = %{tree_id: tree, depth: 0, max_depth: 2, max_budget: 2}

    assert {:ok, encoded} =
             Delegation.run(request("root") |> Map.put("max_depth", 1), context(parent, ceiling))

    root_id = Jason.decode!(encoded)["delegation_id"]
    child_id = "delegation-" <> root_id
    child_state = :sys.get_state(Session.whereis(child_id))

    child_context =
      context(child_id, child_state.opts[:delegation_limits])
      |> Keyword.put(:workspace, child_state.workspace)

    assert {:error, widened} =
             Delegation.run(request("deep") |> Map.put("max_depth", 2), child_context)

    assert Jason.decode!(widened)["code"] == "delegation_limit"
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
