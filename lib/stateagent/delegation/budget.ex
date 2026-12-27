defmodule Stateagent.Delegation.Budget do
  @moduledoc """
  Pure delegation budget ledger: limits normalization, reservations, commitments.

  The event log is authoritative for committed units; the ledger in
  `Stateagent.Delegation.Lifecycle` is a live cache that can be rebuilt by
  folding durable `delegation.requested` events. Keeping the arithmetic pure
  and separate from child supervision makes the concurrency rules testable
  without a running GenServer.

  A reservation starts non-durable. `commit/3` marks it durable after the
  matching `delegation.requested` event is persisted; `release/3` drops it when
  that persistence fails. Because a dispatching task can die between reserve and
  commit, `reconcile/3` also drops non-durable reservations older than
  `@stale_reservation_timeout` so a dead task cannot leak a unit forever.
  """

  @stale_reservation_timeout_ms 30_000
  @stale_reservation_timeout System.convert_time_unit(
                               @stale_reservation_timeout_ms,
                               :millisecond,
                               :native
                             )

  @type limits :: %{
          required(:tree_id) => String.t(),
          required(:depth) => non_neg_integer(),
          required(:max_depth) => non_neg_integer(),
          required(:max_budget) => pos_integer(),
          required(:parent_delegation_id) => String.t() | nil
        }

  @type reservation :: %{
          required(:parent_session_id) => String.t(),
          required(:limits) => limits(),
          required(:inherited_opts) => keyword(),
          required(:durable?) => boolean(),
          required(:committed_at) => integer() | nil,
          optional(:reserved_at) => integer()
        }

  @type budgets :: %{String.t() => %{max_budget: pos_integer(), reservations: map()}}

  @doc "Normalizes caller-supplied limits, rejecting malformed values."
  @spec normalize_limits(String.t(), map()) :: {:ok, limits()} | {:error, term()}
  def normalize_limits(parent, limits) when is_map(limits) do
    limits = Map.new(limits, fn {key, value} -> {normalize_key(key), value} end)

    normalized = %{
      tree_id: Map.get(limits, :tree_id, "session:" <> parent),
      depth: Map.get(limits, :depth, 0),
      max_depth: Map.get(limits, :max_depth, 1),
      max_budget: Map.get(limits, :max_budget, 1),
      parent_delegation_id: Map.get(limits, :parent_delegation_id)
    }

    if is_binary(normalized.tree_id) and normalized.tree_id != "" and
         Enum.all?(
           [normalized.depth, normalized.max_depth, normalized.max_budget],
           &(is_integer(&1) and &1 >= 0)
         ) and normalized.max_budget > 0 do
      {:ok, normalized}
    else
      {:error, :invalid_delegation_limits}
    end
  end

  def normalize_limits(_parent, _limits), do: {:error, :invalid_delegation_limits}

  @doc "Fails when the requested depth would exceed the tree's maximum."
  @spec depth_available(limits()) :: :ok | {:limit, String.t()}
  def depth_available(%{depth: depth, max_depth: max_depth}) when depth >= max_depth,
    do: {:limit, "maximum delegation depth reached"}

  def depth_available(_limits), do: :ok

  @doc "Fails unless a child's limits line up with its recorded parent reservation."
  @spec lineage_valid(budgets(), limits()) :: :ok | {:error, term()}
  def lineage_valid(_budgets, %{parent_delegation_id: nil, depth: 0}), do: :ok

  def lineage_valid(budgets, %{parent_delegation_id: parent_id} = limits)
      when is_binary(parent_id) do
    parent =
      Enum.find_value(budgets, fn {tree_id, budget} ->
        case Map.get(budget.reservations, parent_id) do
          nil -> nil
          reservation -> {tree_id, reservation}
        end
      end)

    case parent do
      {tree_id, %{limits: parent_limits}}
      when tree_id == limits.tree_id and limits.depth == parent_limits.depth + 1 and
             limits.max_depth == parent_limits.max_depth and
             limits.max_budget == parent_limits.max_budget ->
        :ok

      _ ->
        {:error, :delegation_lineage_mismatch}
    end
  end

  def lineage_valid(_budgets, _limits), do: {:error, :delegation_lineage_mismatch}

  @doc "Returns the tree budget, creating it or rejecting a max-budget mismatch."
  @spec budget_for(budgets(), limits()) ::
          {:ok, %{max_budget: pos_integer(), reservations: map()}} | {:error, term()}
  def budget_for(budgets, limits) do
    case Map.get(budgets, limits.tree_id) do
      nil -> {:ok, %{max_budget: limits.max_budget, reservations: %{}}}
      %{max_budget: max} = budget when max == limits.max_budget -> {:ok, budget}
      _budget -> {:error, :delegation_limits_mismatch}
    end
  end

  @doc "Adds one reservation or returns the existing identical reservation."
  @spec reserve(map(), String.t(), String.t(), limits(), keyword()) ::
          {:ok, map()} | {:limit, String.t()} | {:error, term()}
  def reserve(budget, id, parent, limits, inherited_opts) do
    case Map.get(budget.reservations, id) do
      nil when map_size(budget.reservations) >= budget.max_budget ->
        {:limit, "delegation budget exhausted"}

      nil ->
        reservation = %{
          parent_session_id: parent,
          limits: limits,
          inherited_opts: immutable_inherited_opts(inherited_opts),
          durable?: false,
          committed_at: nil,
          reserved_at: System.monotonic_time()
        }

        {:ok, %{budget | reservations: Map.put(budget.reservations, id, reservation)}}

      %{parent_session_id: ^parent, limits: ^limits} ->
        {:ok, budget}

      _reservation ->
        {:error, :delegation_reservation_mismatch}
    end
  end

  @doc "Marks the named reservation durable and committed."
  @spec commit(budgets(), String.t(), String.t()) :: budgets()
  def commit(budgets, parent, id) do
    Map.new(budgets, fn {tree_id, budget} ->
      reservations =
        Map.update(budget.reservations, id, nil, fn
          %{parent_session_id: ^parent} = reservation ->
            %{reservation | durable?: true, committed_at: System.monotonic_time()}

          reservation ->
            reservation
        end)
        |> Map.reject(fn {_id, reservation} -> is_nil(reservation) end)

      {tree_id, %{budget | reservations: reservations}}
    end)
  end

  @doc "Drops a non-durable reservation after its event failed to persist."
  @spec release(budgets(), String.t(), String.t()) :: budgets()
  def release(budgets, parent, id) do
    Map.new(budgets, fn {tree_id, budget} ->
      reservation = Map.get(budget.reservations, id)

      if reservation && reservation.parent_session_id == parent && !reservation.durable? do
        {tree_id, %{budget | reservations: Map.delete(budget.reservations, id)}}
      else
        {tree_id, budget}
      end
    end)
  end

  @doc """
  Rebuilds one tree's ledger from durable evidence plus in-flight reservations.

  `ledger` is the durable reservation list, and `read_at` a time taken before
  that read began: taken any later, a request committed during the read is
  missing from both and its unit is handed out twice. Live
  reservations are those created after that read; stale non-durable
  reservations from a dead dispatcher are discarded. The ledger records only a
  persona, so a reservation already held here keeps the capabilities it inherited.
  """
  @spec reconcile(budgets(), String.t(), {list(), integer()}) :: budgets()
  def reconcile(budgets, tree_id, {ledger, read_at}) do
    current = Map.get(budgets, tree_id)
    now = System.monotonic_time()

    live =
      if current do
        Map.filter(current.reservations, fn {_id, reservation} ->
          live?(reservation, read_at, now)
        end)
      else
        %{}
      end

    durable =
      Enum.reduce(ledger, %{}, fn %{id: id, parent: parent, limits: limits} = entry, acc ->
        case normalize_limits(parent, limits) do
          {:ok, %{tree_id: ^tree_id} = normalized} ->
            Map.put(acc, id, %{
              parent_session_id: parent,
              limits: normalized,
              inherited_opts: held_opts(current, id, parent) || recorded_opts(entry),
              durable?: true,
              committed_at: nil
            })

          _ ->
            acc
        end
      end)

    max_budget =
      case Map.values(durable) do
        [%{limits: limits} | _] -> limits.max_budget
        [] -> current && current.max_budget
      end

    if max_budget do
      Map.put(budgets, tree_id, %{max_budget: max_budget, reservations: Map.merge(durable, live)})
    else
      Map.delete(budgets, tree_id)
    end
  end

  @doc "Finds a reservation for a delegation owned by the given parent session."
  @spec find_reservation(budgets(), map()) :: reservation() | nil
  def find_reservation(budgets, context) do
    Enum.find_value(budgets, fn {_tree, budget} ->
      case Map.get(budget.reservations, context.delegation_id) do
        %{parent_session_id: parent} = reservation when parent == context.session_id ->
          reservation

        _ ->
          nil
      end
    end)
  end

  @doc "Derives a child's inherited limits from its parent reservation."
  @spec child_limits(limits() | nil, String.t()) :: map()
  def child_limits(nil, _delegation_id), do: %{}

  def child_limits(limits, delegation_id) do
    %{
      tree_id: limits.tree_id,
      depth: limits.depth + 1,
      max_depth: limits.max_depth,
      max_budget: limits.max_budget,
      parent_delegation_id: delegation_id
    }
  end

  @doc "Projects the public limits returned to callers."
  @spec public_limits(limits()) :: map()
  def public_limits(limits),
    do: Map.take(limits, [:tree_id, :depth, :max_depth, :max_budget, :parent_delegation_id])

  @doc "Keeps only the immutable capability and persona options a reservation may inherit."
  @spec immutable_inherited_opts(keyword()) :: keyword()
  def immutable_inherited_opts(opts) do
    Keyword.take(opts, [
      :delegation_profiles,
      :delegation_models,
      :delegation_capability_evidence,
      :persona_snapshot
    ])
  end

  @doc "Inherited capability options from a reservation, or the caller's when absent."
  @spec inherited_opts(reservation() | nil, keyword()) :: keyword()
  def inherited_opts(nil, opts), do: immutable_inherited_opts(opts)
  def inherited_opts(reservation, _opts), do: reservation.inherited_opts

  defp held_opts(%{reservations: reservations}, id, parent) do
    case reservations do
      %{^id => %{parent_session_id: ^parent, inherited_opts: opts}} -> opts
      _missing -> nil
    end
  end

  defp held_opts(nil, _id, _parent), do: nil

  defp recorded_opts(entry),
    do: entry |> Map.get(:inherited_opts, []) |> immutable_inherited_opts()

  defp live?(%{durable?: true, committed_at: committed_at}, read_at, _now),
    do: is_nil(committed_at) or committed_at >= read_at

  defp live?(reservation, _read_at, now) do
    case Map.get(reservation, :reserved_at) do
      nil -> true
      reserved_at -> now - reserved_at <= @stale_reservation_timeout
    end
  end

  defp normalize_key(key)
       when key in ~w(tree_id depth max_depth max_budget parent_delegation_id)a,
       do: key

  defp normalize_key("tree_id"), do: :tree_id
  defp normalize_key("depth"), do: :depth
  defp normalize_key("max_depth"), do: :max_depth
  defp normalize_key("max_budget"), do: :max_budget
  defp normalize_key("parent_delegation_id"), do: :parent_delegation_id
  defp normalize_key(key), do: key
end
