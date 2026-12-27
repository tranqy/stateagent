defmodule Stateagent.SessionHistory.Scope do
  @moduledoc """
  The set of sessions one session may read, resolved from durable
  delegation records.

  A scope always holds its own session (`:self`). `resolve/2` adds the
  session's delegation tree in a straight line only:

    * **ancestors** — the parent that delegated to this session, its
      parent, and so on up to the root;
    * **descendants** — every child this session delegated to, their
      children, and so on.

  Siblings, cousins, uncles and unrelated sessions are never in scope: the
  walk only goes up from `self` and down from `self`, never down from an
  ancestor.

  ## Where edges come from

  An edge `parent → child` exists only when the parent session's own
  `delegation.*` events, folded by `Stateagent.Delegation.Events.fold/1`,
  record `child.session_id` for one of its delegations. Those events are
  written by the harness (`Stateagent.Delegation.Lifecycle`), never by a
  model, and the child session id itself is chosen by the harness. Nothing
  a model supplies — tool input, a claimed session id in a message — can
  add a session to a scope. Upward lookup uses a JSON index query only to
  find *candidate* parents, then confirms each by the same fold; a child
  claimed by more than one parent is treated as having no parent (the
  conservative reading of a record that should be impossible).

  ## Ancestor visibility

  Reading an ancestor exposes that ancestor's own spine, but not the
  structural records of its other delegations: `delegation.*` events for
  any delegation other than the one leading toward `self`, and calls to and
  results of the delegation tools, are hidden (`visible?/2`). That keeps a
  sibling's results out of a child's view. The ancestor's own prose (its
  model responses and final answers) can still restate what it learned from
  other children; that is part of what the ancestor itself saw.

  Resolution is bounded by `:max_depth` (per direction) and
  `:max_sessions`; sessions past either cap are left out of scope and
  `truncated?` is set.

  This module is the scope half of the query layer: a caller may also
  build a scope directly with `self_only/1` or `new/2` and run
  `Stateagent.SessionHistory` over it.
  """

  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Events

  @delegation_types ~w(
    delegation.requested
    delegation.candidate_evaluated
    delegation.selected
    delegation.user_decided
    delegation.acknowledgement_required
    delegation.launched
    delegation.progressed
    delegation.continued
    delegation.cancelled
    delegation.failed
    delegation.completed
  )
  # Lifecycle events are the ones whose payload can carry `child.session_id`.
  @child_types ~w(
    delegation.launched
    delegation.progressed
    delegation.continued
    delegation.cancelled
    delegation.failed
    delegation.completed
  )
  @delegation_tools ~w(delegate delegation_decide delegation_status delegation_cancel delegation_result)

  @defaults [max_depth: 8, max_sessions: 32]

  @type relation :: :self | :ancestor | :descendant

  @type entry :: %{
          session_id: String.t(),
          relation: relation(),
          distance: non_neg_integer(),
          delegation_id: String.t() | nil,
          via_delegation_id: String.t() | nil
        }

  @typedoc """
  `entries` are ordered: self, then ancestors nearest first, then
  descendants breadth-first. For a descendant, `delegation_id` is the
  delegation that created it. For an ancestor, `via_delegation_id` is its
  delegation that leads toward `self`.
  """
  @type t :: %__MODULE__{self: String.t(), entries: [entry()], truncated?: boolean()}

  @enforce_keys [:self, :entries]
  defstruct [:self, :entries, truncated?: false]

  @doc "A scope holding only `session_id` (no delegation tree)."
  @spec self_only(String.t()) :: t()
  def self_only(session_id) when is_binary(session_id),
    do: %__MODULE__{self: session_id, entries: [self_entry(session_id)]}

  @doc """
  Builds a scope from trusted, caller-resolved entries (for example a
  project-memory scope). `self` is always added first.
  """
  @spec new(String.t(), [entry()]) :: t()
  def new(session_id, entries) when is_binary(session_id) and is_list(entries) do
    others = Enum.reject(entries, &(&1.session_id == session_id))
    %__MODULE__{self: session_id, entries: [self_entry(session_id) | others]}
  end

  @doc """
  Resolves `session_id`'s delegation-tree scope from durable delegation
  records. Options: `:max_depth` (default 8 per direction) and
  `:max_sessions` (default 32, including self).
  """
  @spec resolve(String.t(), keyword()) :: t()
  def resolve(session_id, opts \\ []) when is_binary(session_id) do
    opts = Keyword.merge(@defaults, opts)
    max_depth = opts[:max_depth]
    max_sessions = max(opts[:max_sessions], 1)

    {ancestors, up_truncated?} = ancestors(session_id, max_depth)
    seen = MapSet.new([session_id | Enum.map(ancestors, & &1.session_id)])
    {descendants, down_truncated?} = descendants(session_id, max_depth, seen)

    entries = [self_entry(session_id) | ancestors ++ descendants]
    {kept, dropped} = Enum.split(entries, max_sessions)

    %__MODULE__{
      self: session_id,
      entries: kept,
      truncated?: up_truncated? or down_truncated? or dropped != []
    }
  end

  @doc "Session ids in scope, in entry order."
  @spec session_ids(t()) :: [String.t()]
  def session_ids(%__MODULE__{entries: entries}), do: Enum.map(entries, & &1.session_id)

  @doc "The entry for `session_id`, or `nil` when it is out of scope."
  @spec entry(t(), String.t()) :: entry() | nil
  def entry(%__MODULE__{entries: entries}, session_id),
    do: Enum.find(entries, &(&1.session_id == session_id))

  @doc "Whether `session_id` is in scope."
  @spec member?(t(), String.t()) :: boolean()
  def member?(scope, session_id), do: entry(scope, session_id) != nil

  @doc """
  Whether an event of an in-scope session may be shown. Self and
  descendants show everything; an ancestor hides its other delegations'
  records and its delegation-tool calls and results.
  """
  @spec visible?(entry(), map()) :: boolean()
  def visible?(%{relation: :ancestor, via_delegation_id: via}, %{type: type} = event) do
    cond do
      type in @delegation_types -> event.payload["delegation_id"] == via
      type in ["tool.call", "tool.result"] -> event.payload["name"] not in @delegation_tools
      true -> true
    end
  end

  def visible?(_entry, _event), do: true

  @doc "A short human label: `self`, `parent`, `child`, `ancestor(2)`, `descendant(3)`."
  @spec label(entry()) :: String.t()
  def label(%{relation: :self}), do: "self"
  def label(%{relation: :ancestor, distance: 1}), do: "parent"
  def label(%{relation: :descendant, distance: 1}), do: "child"
  def label(%{relation: relation, distance: n}), do: "#{relation}(#{n})"

  # ---------------------------------------------------------------------------
  # Edges

  defp self_entry(session_id),
    do: %{
      session_id: session_id,
      relation: :self,
      distance: 0,
      delegation_id: nil,
      via_delegation_id: nil
    }

  # `[{delegation_id, child_session_id}]` recorded by `session_id`'s own
  # delegation events, in the order the delegations were requested.
  defp children_of(session_id) do
    events = Events.list_session(session_id, types: @delegation_types)
    position = events |> Enum.with_index() |> Map.new(fn {e, i} -> {e.event_id, i} end)

    events
    |> DelegationEvents.fold()
    |> Map.fetch!(:delegations)
    |> Map.values()
    |> Enum.flat_map(fn node ->
      case node.child do
        %{"session_id" => child} when is_binary(child) and child != "" and child != session_id ->
          [{Map.fetch!(position, node.event_id), node.id, child}]

        _ ->
          []
      end
    end)
    |> Enum.sort()
    |> Enum.map(fn {_position, delegation_id, child} -> {delegation_id, child} end)
  end

  # The one confirmed `{parent_session_id, delegation_id}` of `session_id`.
  defp parent_of(session_id) do
    confirmed =
      session_id
      |> Events.list_delegation_parent_candidates(@child_types)
      |> Enum.flat_map(fn candidate ->
        candidate
        |> children_of()
        |> Enum.filter(fn {_delegation_id, child} -> child == session_id end)
        |> Enum.map(fn {delegation_id, _child} -> {candidate, delegation_id} end)
      end)

    case confirmed do
      [{parent, delegation_id}] -> {parent, delegation_id}
      _none_or_ambiguous -> nil
    end
  end

  defp ancestors(session_id, max_depth),
    do: walk_up(session_id, 1, max_depth, MapSet.new([session_id]), [])

  defp walk_up(current, distance, max_depth, seen, acc) do
    case parent_of(current) do
      nil ->
        {Enum.reverse(acc), false}

      {_parent, _delegation_id} when distance > max_depth ->
        {Enum.reverse(acc), true}

      {parent, delegation_id} ->
        if MapSet.member?(seen, parent) do
          {Enum.reverse(acc), false}
        else
          entry = %{
            session_id: parent,
            relation: :ancestor,
            distance: distance,
            delegation_id: nil,
            via_delegation_id: delegation_id
          }

          walk_up(parent, distance + 1, max_depth, MapSet.put(seen, parent), [entry | acc])
        end
    end
  end

  defp descendants(session_id, max_depth, seen) do
    walk_down([session_id], 1, max_depth, seen, [])
  end

  defp walk_down([], _distance, _max_depth, _seen, acc), do: {Enum.reverse(acc), false}

  defp walk_down(frontier, distance, max_depth, seen, acc) do
    edges = Enum.flat_map(frontier, &children_of/1)

    cond do
      edges == [] ->
        {Enum.reverse(acc), false}

      distance > max_depth ->
        {Enum.reverse(acc), true}

      true ->
        {next, seen, acc} =
          Enum.reduce(edges, {[], seen, acc}, fn {delegation_id, child}, {next, seen, acc} ->
            if MapSet.member?(seen, child) do
              {next, seen, acc}
            else
              entry = %{
                session_id: child,
                relation: :descendant,
                distance: distance,
                delegation_id: delegation_id,
                via_delegation_id: nil
              }

              {[child | next], MapSet.put(seen, child), [entry | acc]}
            end
          end)

        walk_down(Enum.reverse(next), distance + 1, max_depth, seen, acc)
    end
  end
end
