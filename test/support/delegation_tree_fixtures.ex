defmodule Stateagent.DelegationTreeFixtures do
  @moduledoc """
  Seeds delegation trees on the event spine exactly as
  `Stateagent.Delegation.Lifecycle` records them: a durable
  `delegation.requested` on the parent's spine, then a `delegation.launched`
  naming the harness-chosen child session id.
  """

  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Events
  alias Stateagent.EventsFixtures

  @doc "Records `parent → child`; returns `{delegation_id, context}`."
  def delegate!(parent, child, objective \\ "work") do
    delegation_id = Ecto.UUID.generate()

    {:ok, context} =
      DelegationEvents.requested(parent, %{
        delegation_id: delegation_id,
        parent: %{session_id: parent},
        requested: %{objective: objective}
      })

    {:ok, context} = DelegationEvents.launched(context, %{child: %{session_id: child}})
    {delegation_id, context}
  end

  @doc """
  Builds this tree (plus an unrelated session `u`), returning the session
  ids and the delegation ids/contexts by name:

      root ─┬─ a ── a1
            └─ b ── b1
  """
  def tree! do
    [root, a, b, a1, b1, u] =
      for name <- ~w(root a b a1 b1 u), do: "#{name}-#{EventsFixtures.unique_session_id()}"

    for sid <- [root, a, b, a1, b1, u],
        do: {:ok, _} = Events.emit(sid, "session.started", %{})

    {d_a, c_a} = delegate!(root, a, "objective for a")
    {d_b, c_b} = delegate!(root, b, "objective for b")
    {d_a1, _} = delegate!(a, a1, "objective for a1")
    {d_b1, _} = delegate!(b, b1, "objective for b1")

    %{
      root: root,
      a: a,
      b: b,
      a1: a1,
      b1: b1,
      u: u,
      d_a: d_a,
      d_b: d_b,
      d_a1: d_a1,
      d_b1: d_b1,
      c_a: c_a,
      c_b: c_b
    }
  end
end
