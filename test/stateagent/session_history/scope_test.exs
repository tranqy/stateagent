defmodule Stateagent.SessionHistory.ScopeTest do
  use Stateagent.DataCase, async: false

  import Stateagent.DelegationTreeFixtures

  alias Stateagent.Events
  alias Stateagent.SessionHistory.Scope

  defp ids(scope), do: scope |> Scope.session_ids() |> MapSet.new()

  test "a middle session sees its ancestors and descendants, never a sibling or cousin" do
    t = tree!()
    scope = Scope.resolve(t.a)

    assert ids(scope) == MapSet.new([t.a, t.root, t.a1])
    refute Scope.member?(scope, t.b)
    refute Scope.member?(scope, t.b1)
    refute Scope.member?(scope, t.u)

    assert %{relation: :ancestor, distance: 1, via_delegation_id: via} =
             Scope.entry(scope, t.root)

    assert via == t.d_a
    assert %{relation: :descendant, distance: 1, delegation_id: d} = Scope.entry(scope, t.a1)
    assert d == t.d_a1
    assert hd(scope.entries).relation == :self
    refute scope.truncated?
  end

  test "the root sees the whole tree; a leaf sees only its ancestor line" do
    t = tree!()

    # Self first, then descendants breadth-first in request order.
    assert Scope.session_ids(Scope.resolve(t.root)) == [t.root, t.a, t.b, t.a1, t.b1]

    leaf = Scope.resolve(t.a1)
    assert ids(leaf) == MapSet.new([t.a1, t.a, t.root])
    assert %{relation: :ancestor, distance: 2, via_delegation_id: via} = Scope.entry(leaf, t.root)
    assert via == t.d_a
    assert Scope.label(Scope.entry(leaf, t.root)) == "ancestor(2)"
  end

  test "an unrelated session and a session with no delegations are self-only" do
    t = tree!()
    assert Scope.session_ids(Scope.resolve(t.u)) == [t.u]
    assert Scope.session_ids(Scope.resolve("never-seen")) == ["never-seen"]
  end

  test "non-delegation events and orphan lifecycle events never create an edge" do
    t = tree!()

    # A message or tool result that merely *mentions* a child session id.
    {:ok, _} = Events.emit(t.u, "message.user", %{"child" => %{"session_id" => t.a}})

    {:ok, _} =
      Events.emit(t.u, "tool.result", %{"name" => "bash", "child" => %{"session_id" => t.a}})

    # A lifecycle event with no `delegation.requested` behind it.
    {:ok, _} =
      Events.emit(t.u, "delegation.launched", %{
        "delegation_id" => "orphan",
        "child" => %{"session_id" => t.a}
      })

    assert ids(Scope.resolve(t.a)) == MapSet.new([t.a, t.root, t.a1])
    refute Scope.member?(Scope.resolve(t.u), t.a)
  end

  test "a child claimed by two parents is treated as having none (conservative)" do
    t = tree!()
    delegate!(t.u, t.a)

    scope = Scope.resolve(t.a)
    refute Scope.member?(scope, t.root)
    refute Scope.member?(scope, t.u)
    # Its own descendants are unaffected.
    assert Scope.member?(scope, t.a1)
  end

  test "cycles terminate and every session appears once" do
    t = tree!()
    delegate!(t.a1, t.a)

    scope = Scope.resolve(t.a1)
    ids = Scope.session_ids(scope)
    assert ids == Enum.uniq(ids)
  end

  test "depth and session caps truncate the scope" do
    t = tree!()

    shallow = Scope.resolve(t.root, max_depth: 1)
    assert ids(shallow) == MapSet.new([t.root, t.a, t.b])
    assert shallow.truncated?

    up = Scope.resolve(t.a1, max_depth: 1)
    assert ids(up) == MapSet.new([t.a1, t.a])
    assert up.truncated?

    small = Scope.resolve(t.root, max_sessions: 2)
    assert length(small.entries) == 2
    assert small.truncated?
  end

  describe "ancestor visibility" do
    test "hides the ancestor's other delegations and its delegation-tool traffic" do
      t = tree!()
      scope = Scope.resolve(t.a)
      root = Scope.entry(scope, t.root)

      on_path = %{type: "delegation.completed", payload: %{"delegation_id" => t.d_a}}
      sibling = %{type: "delegation.completed", payload: %{"delegation_id" => t.d_b}}
      delegate_result = %{type: "tool.result", payload: %{"name" => "delegation_result"}}
      own_tool = %{type: "tool.result", payload: %{"name" => "read_file"}}
      message = %{type: "message.user", payload: %{"text" => "hi"}}

      assert Scope.visible?(root, on_path)
      refute Scope.visible?(root, sibling)
      refute Scope.visible?(root, delegate_result)
      assert Scope.visible?(root, own_tool)
      assert Scope.visible?(root, message)

      # Self and descendants show everything.
      assert Scope.visible?(Scope.entry(scope, t.a), sibling)
      assert Scope.visible?(Scope.entry(scope, t.a1), delegate_result)
    end
  end

  test "new/2 builds a caller-resolved scope with self first" do
    entry = %{
      session_id: "other",
      relation: :descendant,
      distance: 1,
      delegation_id: "d",
      via_delegation_id: nil
    }

    scope = Scope.new("me", [entry, %{entry | session_id: "me"}])
    assert Scope.session_ids(scope) == ["me", "other"]
    assert Scope.session_ids(Scope.self_only("me")) == ["me"]
  end
end
