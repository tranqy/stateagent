defmodule Stateagent.Delegation.Preferences do
  @moduledoc """
  Durable policy precedence for delegation.

  Precedence is `dispatch > session > persona > project > global`. At every
  layer an explicit `disallowed` choice is accumulated before force/prefer/avoid
  hints, so a narrower request can refine selection but can never re-authorize a
  harness or model prohibited by the user at any scope. `priorities` are soft
  signals only. `manual_only` is the most restrictive routing mode, followed
  by `ask_first`, then `automatic`.

  Global, project, and persona preferences persist in `delegation_preferences`;
  a persona preference's `scope_id` is the persona id. Persona preferences carry
  soft signals only (`preferred`, `avoided`, `priorities`, optionally
  `routing_mode`), so a persona can never force or prohibit a harness. Session
  and dispatch preferences are appended to the event spine and restored by
  `fold/1`; callers combine both sources with `effective/2`.
  """

  alias Stateagent.Delegation.{Preference, PreferenceRecord}
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Repo

  @durable_scopes [:global, :project, :persona]

  @spec put(Preference.t()) :: {:ok, Preference.t()} | {:error, term()}
  def put(%Preference{scope: scope} = preference) when scope in @durable_scopes do
    # Re-validate through the serialized form and persist the NORMALIZED
    # preference. The previous pinned match (`{:ok, ^preference}`) silently
    # skipped persistence whenever the input was structurally equal but not
    # key-identical to its round-trip (e.g. atom-keyed priorities), because
    # `to_map/1` stringifies nested keys and `new/1` only re-atomizes the
    # scope and routing mode.
    with {:ok, preference} <- Preference.new(Preference.to_map(preference)) do
      attrs = %{
        scope: Atom.to_string(preference.scope),
        scope_id: scope_id(preference),
        policy: Preference.to_map(preference)
      }

      record =
        Repo.get_by(PreferenceRecord, scope: attrs.scope, scope_id: attrs.scope_id) ||
          %PreferenceRecord{}

      case record |> PreferenceRecord.changeset(attrs) |> Repo.insert_or_update() do
        {:ok, _record} -> {:ok, preference}
        error -> error
      end
    end
  end

  def put(%Preference{} = preference), do: {:error, {:non_durable_scope, preference.scope}}

  @spec get(:global | :project | :persona, String.t() | nil) ::
          {:ok, Preference.t() | nil} | {:error, term()}
  def get(scope, id \\ nil) when scope in @durable_scopes do
    record =
      Repo.get_by(PreferenceRecord,
        scope: Atom.to_string(scope),
        scope_id: scope_id(%Preference{scope: scope, scope_id: id})
      )

    if record, do: Preference.new(record.policy), else: {:ok, nil}
  end

  @doc "Appends a session or per-dispatch preference change to the event spine."
  def record(session_id, preference, opts \\ [])

  def record(session_id, %Preference{scope: scope} = preference, opts)
      when scope in [:session, :dispatch] do
    with {:ok, ^preference} <- Preference.new(Preference.to_map(preference)) do
      Events.emit(
        session_id,
        "delegation.preference",
        %{"schema_version" => 1, "preference" => Preference.to_map(preference)},
        provenance: Events.provenance(:user, Keyword.get(opts, :actor_id, "operator")),
        causation_id: Keyword.get(opts, :causation_id),
        correlation_id: Keyword.get(opts, :correlation_id)
      )
    end
  end

  def record(_session_id, %Preference{} = preference, _opts),
    do: {:error, {:durable_scope_required, preference.scope}}

  @doc "Purely restores the latest valid session and dispatch preferences from events."
  def fold(events) when is_list(events) do
    fold_events(events, :all)
  end

  @doc "Restores session policy plus only the dispatch preference for `dispatch_id`."
  def fold(events, dispatch_id) when is_list(events) and is_binary(dispatch_id) do
    fold_events(events, {:dispatch, dispatch_id})
  end

  defp fold_events(events, dispatch_filter) do
    Enum.reduce_while(events, {:ok, %{}}, fn
      %Event{type: "delegation.preference", payload: %{"preference" => preference}}, {:ok, acc} ->
        fold_preference(preference, acc, dispatch_filter)

      %{type: "delegation.preference", payload: %{"preference" => preference}}, {:ok, acc} ->
        fold_preference(preference, acc, dispatch_filter)

      _event, result ->
        {:cont, result}
    end)
  end

  @doc "Combines scope-specific preferences and validates their public references."
  def effective(preferences, profiles \\ []) when is_list(preferences) do
    with {:ok, normalized} <- normalize_preferences(preferences),
         :ok <- validate_profiles(normalized, profiles) do
      ordered = Enum.sort_by(normalized, &scope_rank(&1.scope))
      {:ok, Enum.reduce(ordered, blank(), &merge/2)}
    end
  end

  defp fold_preference(raw, acc, dispatch_filter) do
    case Preference.new(raw) do
      {:ok, %Preference{scope: :session} = preference} ->
        {:cont, {:ok, Map.put(acc, :session, preference)}}

      {:ok, %Preference{scope: :dispatch} = preference}
      when dispatch_filter == :all or dispatch_filter == {:dispatch, preference.scope_id} ->
        {:cont, {:ok, Map.put(acc, :dispatch, preference)}}

      {:ok, %Preference{scope: :dispatch}} ->
        {:cont, {:ok, acc}}

      {:ok, preference} ->
        {:halt, {:error, {:invalid_event_scope, preference.scope}}}

      {:error, reason} ->
        {:halt, {:error, {:invalid_preference_event, reason}}}
    end
  end

  defp normalize_preferences(preferences),
    do:
      Enum.reduce_while(preferences, {:ok, []}, fn preference, {:ok, acc} ->
        case Preference.new(Preference.to_map(preference)) do
          {:ok, value} -> {:cont, {:ok, [value | acc]}}
          error -> {:halt, error}
        end
      end)

  defp validate_profiles(_preferences, []), do: :ok

  defp validate_profiles(preferences, profiles) do
    known = MapSet.new(Enum.map(profiles, & &1.identity.id))

    if Enum.all?(preferences, fn pref ->
         Enum.all?(
           [pref.forced, pref.preferred, pref.avoided, pref.disallowed],
           &MapSet.subset?(MapSet.new(Map.keys(&1)), known)
         )
       end), do: :ok, else: {:error, :unknown_harness_preference}
  end

  defp blank,
    do: %{
      routing_mode: :automatic,
      forced: %{},
      preferred: %{},
      avoided: %{},
      disallowed: %{},
      priorities: %{}
    }

  defp merge(preference, effective) do
    disallowed = merge_disallowed(effective.disallowed, preference.disallowed)
    forced = Map.merge(effective.forced, preference.forced) |> Map.drop(Map.keys(disallowed))

    %{
      effective
      | routing_mode: restrictive_mode(effective.routing_mode, preference.routing_mode),
        disallowed: disallowed,
        forced: forced,
        preferred:
          Map.merge(effective.preferred, preference.preferred) |> Map.drop(Map.keys(disallowed)),
        avoided:
          Map.merge(effective.avoided, preference.avoided) |> Map.drop(Map.keys(disallowed)),
        priorities: Map.merge(effective.priorities, preference.priorities)
    }
  end

  defp merge_disallowed(left, right) do
    Map.merge(left, right, fn _harness_id, broader_models, narrower_models ->
      if broader_models == [] or narrower_models == [] do
        []
      else
        Enum.sort(Enum.uniq(broader_models ++ narrower_models))
      end
    end)
  end

  defp restrictive_mode(current, nil), do: current

  defp restrictive_mode(left, right),
    do: if(mode_rank(left) >= mode_rank(right), do: left, else: right)

  defp mode_rank(:automatic), do: 0
  defp mode_rank(:ask_first), do: 1
  defp mode_rank(:manual_only), do: 2
  defp scope_rank(:global), do: 0
  defp scope_rank(:project), do: 1
  defp scope_rank(:persona), do: 2
  defp scope_rank(:session), do: 3
  defp scope_rank(:dispatch), do: 4
  defp scope_id(%Preference{scope: :global}), do: "global"
  defp scope_id(%Preference{scope_id: id}), do: id
end
