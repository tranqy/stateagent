defmodule Stateagent.Delegation.BudgetTest do
  use ExUnit.Case, async: true

  alias Stateagent.Delegation.Budget

  @past_native System.convert_time_unit(3_600_000, :millisecond, :native)

  test "reconcile keeps fresh non-durable reservations" do
    tree = "tree-fresh"
    limits = limits(tree)
    now = System.monotonic_time()
    reservation = reservation(limits, reserved_at: now)
    budgets = %{tree => %{max_budget: 1, reservations: %{"d1" => reservation}}}

    assert %{^tree => %{reservations: %{"d1" => _}}} = Budget.reconcile(budgets, tree, {[], now})
  end

  test "reconcile drops stale non-durable reservations left by a dead dispatcher" do
    tree = "tree-stale"
    limits = limits(tree)
    now = System.monotonic_time()
    stale = reservation(limits, reserved_at: now - @past_native)
    budgets = %{tree => %{max_budget: 1, reservations: %{"d1" => stale}}}

    assert Budget.reconcile(budgets, tree, {[], now}) ==
             %{tree => %{max_budget: 1, reservations: %{}}}
  end

  test "reconcile rebuilds durable reservations from the ledger" do
    tree = "tree-durable"
    limits = limits(tree)
    now = System.monotonic_time()
    ledger = [%{id: "d1", parent: "parent", limits: limits}]

    assert %{^tree => %{reservations: %{"d1" => %{durable?: true}}}} =
             Budget.reconcile(%{}, tree, {ledger, now})
  end

  test "reconcile keeps the options a committed reservation already inherited" do
    tree = "tree-inherited"
    limits = limits(tree)
    models = %{"claude" => ["claude/stub"]}
    {:ok, budget} = Budget.budget_for(%{}, limits)
    {:ok, budget} = Budget.reserve(budget, "d1", "parent", limits, delegation_models: models)
    budgets = Budget.commit(%{tree => budget}, "parent", "d1")

    # Read after the commit, so the ledger's copy is the one that is kept.
    ledger = [%{id: "d1", parent: "parent", limits: limits}]
    read_at = System.monotonic_time() + 1

    assert Budget.reconcile(budgets, tree, {ledger, read_at})[tree].reservations["d1"].inherited_opts ==
             [delegation_models: models]

    # Another parent's entry under the same id inherits nothing from it.
    other = [%{id: "d1", parent: "other", limits: limits}]

    assert Budget.reconcile(budgets, tree, {other, read_at})[tree].reservations["d1"].inherited_opts ==
             []
  end

  test "reserve enforces max_budget and commit marks the reservation durable" do
    tree = "tree-commit"
    limits = limits(tree)

    {:ok, budget} = Budget.budget_for(%{}, limits)
    {:ok, budget} = Budget.reserve(budget, "d1", "parent", limits, [])
    assert {:limit, _reason} = Budget.reserve(budget, "d2", "parent", limits, [])

    budgets = Budget.commit(%{tree => budget}, "parent", "d1")
    assert budgets[tree].reservations["d1"].durable?
    assert is_integer(budgets[tree].reservations["d1"].committed_at)
  end

  test "release drops only non-durable reservations for the owning parent" do
    tree = "tree-release"
    limits = limits(tree)

    {:ok, budget} = Budget.budget_for(%{}, limits)
    {:ok, budget} = Budget.reserve(budget, "d1", "parent", limits, [])
    budgets = %{tree => budget}

    assert Budget.release(budgets, "other-parent", "d1")[tree].reservations["d1"]
    refute Budget.release(budgets, "parent", "d1")[tree].reservations["d1"]
  end

  defp limits(tree) do
    %{tree_id: tree, depth: 0, max_depth: 2, max_budget: 1, parent_delegation_id: nil}
  end

  defp reservation(limits, opts) do
    %{
      parent_session_id: "parent",
      limits: limits,
      inherited_opts: [],
      durable?: false,
      committed_at: nil,
      reserved_at: Keyword.fetch!(opts, :reserved_at)
    }
  end
end
