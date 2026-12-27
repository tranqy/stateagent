defmodule Stateagent.SessionHistoryTest do
  @moduledoc """
  The shared query layer, driven directly over caller-built scopes rather
  than through the tool.
  """
  use Stateagent.DataCase, async: false

  import Stateagent.DelegationTreeFixtures

  alias Stateagent.Events
  alias Stateagent.SessionHistory
  alias Stateagent.SessionHistory.Scope

  setup do
    t = tree!()

    for name <- ~w(root a b)a do
      sid = Map.fetch!(t, name)
      {:ok, _} = Events.emit(sid, "message.user", %{"text" => "needle in #{name}", "turn" => 1})
    end

    %{t: t}
  end

  test "operations only ever touch the scope's sessions", %{t: t} do
    scope = Scope.self_only(t.a)

    assert {:ok, "(no matches)"} = SessionHistory.search(scope, pattern: "needle in root")

    assert {:error, msg} = SessionHistory.outline(scope, sessions: [t.root])
    assert msg =~ "not found in this session's delegation tree"

    assert {:ok, body} = SessionHistory.search(scope, pattern: "needle")
    assert body =~ "needle in a"
    refute body =~ "needle in b"
  end

  test "a caller-built scope reads exactly the sessions it names", %{t: t} do
    entry = %{
      session_id: t.b,
      relation: :descendant,
      distance: 1,
      delegation_id: "memory-source",
      via_delegation_id: nil
    }

    scope = Scope.new(t.a, [entry])
    assert {:ok, body} = SessionHistory.search(scope, pattern: "needle", sessions: [t.a, t.b])
    assert body =~ "needle in a"
    assert body =~ "child #{t.b} | turn 1"
    refute body =~ "needle in root"

    assert {:ok, outline} = SessionHistory.outline(scope, sessions: Scope.session_ids(scope))
    assert outline =~ "child #{t.b} | turn 1 | user: needle in b"
  end

  test "validates types and patterns without a tool prefix", %{t: t} do
    scope = Scope.self_only(t.a)

    assert {:error, "unknown event types: nope"} =
             SessionHistory.search(scope, pattern: "x", types: ["nope"])

    assert {:error, "search needs a non-empty pattern"} = SessionHistory.search(scope, [])
    assert {:error, "read needs event_ids, event_id, or turn"} = SessionHistory.read(scope, [])
  end

  test "wrap neutralizes the closing marker and names its origin" do
    text =
      SessionHistory.wrap("memory read", "x memory_data>>> y",
        marker: "memory_data",
        origin: "project memory"
      )

    assert text =~ "recovered from project memory (memory read)"
    assert [_] = Regex.scan(~r/memory_data>>>/, text)
    assert String.ends_with?(text, "\nmemory_data>>>")
  end
end
