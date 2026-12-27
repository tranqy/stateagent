defmodule Stateagent.Delegation.Router do
  @moduledoc """
  Pure, deterministic selection for a delegated harness and public model id.

  The router receives already-observed `CapabilityProfile`s; it neither refreshes
  capabilities nor launches a runner.  Model ids are supplied separately via
  `:models` because a profile deliberately does not copy adapter-private model
  catalog values.  A `nil` model represents the harness default.
  """

  alias Stateagent.Delegation.{CapabilityProfile, Preferences, TaskRequirements}

  @type candidate_evaluation :: %{
          harness_id: String.t(),
          model_id: String.t() | nil,
          eligible?: boolean(),
          exclusion_reasons: [atom()],
          requirement_match: TaskRequirements.match(),
          preference: %{forced?: boolean(), preferred?: boolean(), avoided?: boolean()},
          scores: %{task_fit: integer(), technical_ability: integer(), user_priority: integer()},
          total_score: integer()
        }

  @type result :: %{
          outcome: :selected | :ask_first | :no_candidate,
          selection: %{harness_id: String.t(), model_id: String.t() | nil} | nil,
          candidates: [candidate_evaluation()],
          rationale: map()
        }

  @doc """
  Evaluates every candidate and returns a structured selection, ask-first, or
  no-candidate result.  `:models` is a map of harness id to public model ids.
  """
  @spec select([CapabilityProfile.t()], TaskRequirements.t(), [term()], keyword()) ::
          {:ok, result()} | {:error, term()}
  def select(profiles, %TaskRequirements{} = requirements, preferences \\ [], opts \\ [])
      when is_list(profiles) and is_list(preferences) and is_list(opts) do
    with :ok <- valid_profiles(profiles),
         {:ok, policy} <- Preferences.effective(preferences, profiles),
         {:ok, result} <- select_effective(profiles, requirements, policy, opts) do
      {:ok, result}
    end
  end

  @doc "Routes from one already-resolved immutable effective-policy snapshot."
  def select_effective(profiles, %TaskRequirements{} = requirements, policy, opts \\ [])
      when is_list(profiles) and is_map(policy) and is_list(opts) do
    with :ok <- valid_profiles(profiles),
         :ok <- valid_effective_policy(policy),
         {:ok, models} <- models(Keyword.get(opts, :models, %{})) do
      candidates =
        profiles
        |> Enum.sort_by(& &1.identity.id)
        |> Enum.flat_map(&candidates_for(&1, models, requirements, policy))
        |> Enum.sort_by(&candidate_sort_key/1)

      {:ok, result(candidates, policy, Keyword.get(opts, :permission_mode_id))}
    end
  end

  defp valid_effective_policy(%{
         routing_mode: mode,
         forced: forced,
         preferred: preferred,
         avoided: avoided,
         disallowed: disallowed,
         priorities: priorities
       })
       when mode in [:automatic, :ask_first, :manual_only] and is_map(forced) and
              is_map(preferred) and is_map(avoided) and is_map(disallowed) and
              is_map(priorities),
       do: :ok

  defp valid_effective_policy(_policy), do: {:error, :invalid_effective_policy}

  defp valid_profiles(profiles) do
    if Enum.all?(profiles, &match?(%CapabilityProfile{}, &1)),
      do: :ok,
      else: {:error, :invalid_profiles}
  end

  defp models(models) when is_map(models) do
    Enum.reduce_while(models, {:ok, %{}}, fn
      {harness_id, model_ids}, {:ok, acc} when is_binary(harness_id) and is_list(model_ids) ->
        if Enum.all?(model_ids, &(is_binary(&1) and String.trim(&1) != "")) do
          {:cont, {:ok, Map.put(acc, harness_id, Enum.sort(Enum.uniq(model_ids)))}}
        else
          {:halt, {:error, {:invalid_models, harness_id}}}
        end

      {_harness_id, _model_ids}, _acc ->
        {:halt, {:error, :invalid_models}}
    end)
  end

  defp models(_models), do: {:error, :invalid_models}

  defp candidates_for(profile, models, requirements, policy) do
    harness_id = profile.identity.id
    model_ids = Map.get(models, harness_id, [nil])
    permission_mode_ids = permission_mode_ids(profile)

    for model_id <- model_ids,
        permission_mode_id <- permission_mode_ids,
        do: evaluate(profile, model_id, permission_mode_id, requirements, policy)
  end

  defp evaluate(profile, model_id, permission_mode_id, requirements, policy) do
    harness_id = profile.identity.id
    match = TaskRequirements.match(profile, requirements)
    forced? = forced?(policy.forced, harness_id, model_id)
    preferred? = matches?(policy.preferred, harness_id, model_id)
    avoided? = matches?(policy.avoided, harness_id, model_id)

    exclusion_reasons =
      []
      |> maybe_add(profile.availability != :available, :unavailable)
      |> maybe_add(not match.compatible?, :requirements_unmet)
      |> maybe_add(disallowed?(policy.disallowed, harness_id, model_id), :disallowed)
      |> maybe_add(map_size(policy.forced) > 0 and not forced?, :not_forced)
      |> Enum.sort()

    scores = %{
      task_fit: match.score,
      technical_ability: MapSet.size(profile.model_features),
      user_priority:
        user_priority_score(profile.hints, policy.priorities) +
          preference_score(preferred?, avoided?)
    }

    %{
      harness_id: harness_id,
      model_id: model_id,
      permission_mode_id: permission_mode_id,
      eligible?: exclusion_reasons == [],
      exclusion_reasons: exclusion_reasons,
      requirement_match: match,
      preference: %{forced?: forced?, preferred?: preferred?, avoided?: avoided?},
      scores: scores,
      total_score: Enum.sum(Map.values(scores))
    }
  end

  defp result(candidates, policy, requested_permission_mode_id) do
    eligible = Enum.filter(candidates, & &1.eligible?)
    highest = eligible |> Enum.map(& &1.total_score) |> Enum.max(fn -> nil end)
    leaders = if highest, do: Enum.filter(eligible, &(&1.total_score == highest)), else: []

    case {eligible, policy.routing_mode, leaders} do
      {[], _mode, _leaders} ->
        %{
          outcome: :no_candidate,
          selection: nil,
          candidates: candidates,
          rationale: %{code: :no_candidate}
        }

      {_eligible, :manual_only, _leaders} ->
        ask_first(candidates, leaders, :manual_only)

      {_eligible, :ask_first, _leaders} ->
        ask_first(candidates, leaders, :policy_ask_first)

      {_eligible, :automatic, [winner]}
      when not is_nil(winner.permission_mode_id) and is_nil(requested_permission_mode_id) ->
        ask_first(candidates, leaders, :permission_mode_required)

      {_eligible, :automatic, [winner]} ->
        %{
          outcome: :selected,
          selection: selection(winner),
          candidates: candidates,
          rationale: %{code: :selected, winner: selection(winner)}
        }

      {_eligible, :automatic, leaders} ->
        ask_first(candidates, leaders, :ambiguous)
    end
  end

  defp ask_first(candidates, leaders, code) do
    %{
      outcome: :ask_first,
      selection: nil,
      candidates: candidates,
      rationale: %{code: code, choices: Enum.map(leaders, &selection/1)}
    }
  end

  defp selection(candidate) do
    %{
      harness_id: candidate.harness_id,
      model_id: candidate.model_id
    }
    |> maybe_put_permission(candidate.permission_mode_id)
  end

  defp maybe_put_permission(selection, nil), do: selection
  defp maybe_put_permission(selection, id), do: Map.put(selection, :permission_mode_id, id)

  defp candidate_sort_key(candidate),
    do: {candidate.harness_id, candidate.model_id || "", candidate.permission_mode_id || ""}

  defp permission_mode_ids(%CapabilityProfile{permissions: permissions}) do
    case Map.get(permissions, :modes) || Map.get(permissions, "modes") do
      modes when is_list(modes) and modes != [] ->
        modes
        |> Enum.map(&(Map.get(&1, :id) || Map.get(&1, "id")))
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.sort()

      _ ->
        [nil]
    end
  end

  defp maybe_add(values, true, value), do: [value | values]
  defp maybe_add(values, false, _value), do: values

  defp forced?(forced, harness_id, model_id), do: matches?(forced, harness_id, model_id)

  defp matches?(choices, harness_id, model_id) do
    case Map.fetch(choices, harness_id) do
      :error -> false
      {:ok, []} -> true
      {:ok, model_ids} -> model_id in model_ids
    end
  end

  defp disallowed?(choices, harness_id, model_id), do: matches?(choices, harness_id, model_id)
  defp preference_score(true, _avoided?), do: 1_000
  defp preference_score(false, true), do: -1_000
  defp preference_score(false, false), do: 0

  defp user_priority_score(hints, priorities) do
    Enum.reduce(priorities, 0, fn {signal, importance}, score ->
      signal = normalize_signal(signal)
      importance = normalize_importance(importance)

      if priority_satisfied?(hints, signal) do
        score + importance
      else
        score
      end
    end)
  end

  defp normalize_signal(signal) when is_atom(signal), do: signal
  defp normalize_signal("cost"), do: :cost
  defp normalize_signal("speed"), do: :speed
  defp normalize_signal("quality"), do: :quality
  defp normalize_signal(_signal), do: nil
  defp normalize_importance(:high), do: 3
  defp normalize_importance("high"), do: 3
  defp normalize_importance(:normal), do: 2
  defp normalize_importance("normal"), do: 2
  defp normalize_importance(_importance), do: 1

  defp priority_satisfied?(hints, :cost), do: Map.get(hints, :cost) in [:low, :economical]

  defp priority_satisfied?(hints, :speed),
    do: Map.get(hints, :speed) == :high or Map.get(hints, :latency) in [:interactive, :low]

  defp priority_satisfied?(hints, :quality), do: Map.get(hints, :quality) == :high
  defp priority_satisfied?(_hints, _signal), do: false
end
