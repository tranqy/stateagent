defmodule Stateagent.Delegation.CapabilitySnapshot do
  @moduledoc """
  Resolves one immutable, provider-neutral delegation catalog for a parent session.

  Discovery happens once at session admission. Only public runner/model identifiers
  and normalized capability fields cross this boundary; provider values and raw
  discovery evidence remain owned by runner adapters.
  """

  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity}
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Catalog

  @enforce_keys [:profiles, :models, :fingerprint, :evidence]
  defstruct [:profiles, :models, :fingerprint, :evidence]

  @type t :: %__MODULE__{
          profiles: [CapabilityProfile.t()],
          models: %{optional(String.t()) => [String.t()]},
          fingerprint: String.t(),
          evidence: map()
        }

  @spec resolve(keyword()) :: {:ok, t()} | {:error, term()}
  def resolve(opts \\ []) do
    entries = Keyword.get_lazy(opts, :entries, &Catalog.entries/0)
    loader = Keyword.get(opts, :capability_loader, Catalog)
    loader_opts = Keyword.get(opts, :capability_opts, [])

    with {:ok, records} <- load(entries, loader, loader_opts) do
      build(records)
    end
  end

  @spec from_public([CapabilityProfile.t()], map()) :: {:ok, t()} | {:error, term()}
  def from_public(profiles, models) when is_list(profiles) and is_map(models) do
    if Enum.all?(profiles, &match?(%CapabilityProfile{}, &1)) and public_models?(models) and
         model_ownership?(profiles, models) do
      profiles =
        Enum.map(profiles, fn profile ->
          %{profile | metadata: Map.put(profile.metadata, :runner_id, profile.identity.id)}
        end)

      evidence = evidence(profiles, models)
      {:ok, snapshot(profiles, models, evidence)}
    else
      {:error, :invalid_delegation_capabilities}
    end
  end

  @spec restore(map()) :: {:ok, t()} | {:error, term()}
  def restore(%{"schema_version" => 1, "fingerprint" => fingerprint} = evidence) do
    with {:ok, profiles} <- restore_profiles(evidence["profiles"]),
         models when is_map(models) <- evidence["models"],
         true <- public_models?(models),
         true <- model_ownership?(profiles, models),
         snapshot <- snapshot(profiles, models, evidence),
         true <- snapshot.fingerprint == fingerprint do
      {:ok, snapshot}
    else
      _ -> {:error, :invalid_delegation_capability_evidence}
    end
  end

  def restore(_), do: {:error, :invalid_delegation_capability_evidence}

  defp load(entries, loader, loader_opts) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case load_one(entry, loader, loader_opts) do
        {:ok, record} -> {:cont, {:ok, [record | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      error -> error
    end
  end

  defp load_one(%{id: id, label: label}, loader, opts) do
    result = loader.capabilities(id, opts)

    snapshot =
      case result do
        {:ok, %Capabilities{runner_id: ^id} = capabilities} -> capabilities
        {:error, reason} -> Capabilities.unavailable(id, reason: public_reason(reason))
        _ -> Capabilities.unknown(id, reason: :invalid_capability_snapshot)
      end

    snapshot = %{snapshot | reason: public_reason(snapshot.reason)}

    with {:ok, identity} <-
           HarnessIdentity.new(
             id: id,
             label: label,
             kind: if(id == "native", do: :native, else: :external)
           ),
         {:ok, profile} <- CapabilityProfile.from_runner_capabilities(identity, snapshot) do
      models =
        if snapshot.availability == :available do
          snapshot.models
          |> Enum.filter(&(&1.availability == :available))
          |> Enum.map(& &1.id)
          |> Enum.uniq()
          |> Enum.sort()
        else
          []
        end

      {:ok, {profile, models, source(snapshot)}}
    end
  end

  defp build(records) do
    profiles = Enum.map(records, &elem(&1, 0))
    models = Map.new(records, fn {profile, ids, _source} -> {profile.identity.id, ids} end)
    sources = Map.new(records, fn {profile, _ids, source} -> {profile.identity.id, source} end)
    evidence = evidence(profiles, models) |> Map.put("sources", sources)
    {:ok, snapshot(profiles, models, evidence)}
  end

  defp snapshot(profiles, models, evidence) do
    canonical = Map.drop(evidence, ["fingerprint"])
    fingerprint = :crypto.hash(:sha256, Jason.encode!(canonical)) |> Base.encode16(case: :lower)
    evidence = Map.put(canonical, "fingerprint", fingerprint)
    %__MODULE__{profiles: profiles, models: models, fingerprint: fingerprint, evidence: evidence}
  end

  defp evidence(profiles, models) do
    %{
      "schema_version" => 1,
      "profiles" => Enum.map(profiles, &profile_evidence/1),
      "models" => models
    }
  end

  defp profile_evidence(profile) do
    %{
      "id" => profile.identity.id,
      "kind" => Atom.to_string(profile.identity.kind),
      "label" => profile.identity.label,
      "availability" => Atom.to_string(profile.availability),
      "observed_at" => profile.observed_at && DateTime.to_iso8601(profile.observed_at),
      "reason" => public_reason(profile.reason),
      "tools" => profile.tools |> Enum.map(&Atom.to_string/1) |> Enum.sort(),
      "task_categories" => profile.task_categories |> Enum.map(&Atom.to_string/1) |> Enum.sort(),
      "model_features" => profile.model_features |> Enum.map(&Atom.to_string/1) |> Enum.sort(),
      "context" => profile.context,
      "workspace" => profile.workspace,
      "permissions" => profile.permissions,
      "continuation" => profile.continuation,
      "concurrency" => profile.concurrency,
      "hints" => profile.hints
    }
  end

  defp restore_profiles(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      with {:ok, tools} <- restore_atoms(value["tools"]),
           {:ok, task_categories} <- restore_atoms(value["task_categories"]),
           {:ok, model_features} <- restore_atoms(value["model_features"]),
           {:ok, identity} <-
             HarnessIdentity.new(
               id: value["id"],
               label: value["label"],
               kind: known_atom(value["kind"], [:native, :external, :custom])
             ),
           {:ok, profile} <-
             CapabilityProfile.new(
               identity: identity,
               availability:
                 known_atom(value["availability"], [:available, :stale, :unknown, :unavailable]),
               observed_at: parse_datetime(value["observed_at"]),
               reason: value["reason"],
               tools: tools,
               task_categories: task_categories,
               model_features: model_features,
               context: value["context"] || %{},
               workspace: value["workspace"] || %{},
               permissions: value["permissions"] || %{},
               continuation: value["continuation"] || %{},
               concurrency: value["concurrency"] || %{},
               hints: value["hints"] || %{},
               metadata: %{runner_id: value["id"]}
             ) do
        {:cont, {:ok, [profile | acc]}}
      else
        _ -> {:halt, {:error, :invalid_delegation_capability_evidence}}
      end
    end)
    |> case do
      {:ok, profiles} -> {:ok, Enum.reverse(profiles)}
      error -> error
    end
  end

  defp restore_profiles(_), do: {:error, :invalid_delegation_capability_evidence}
  defp parse_datetime(nil), do: nil
  defp parse_datetime(value) when is_binary(value), do: DateTime.from_iso8601(value) |> elem(1)

  defp restore_atoms(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case existing_atom(value) do
        {:ok, atom} -> {:cont, {:ok, [atom | acc]}}
        :error -> {:halt, {:error, :invalid_delegation_capability_evidence}}
      end
    end)
    |> case do
      {:ok, atoms} -> {:ok, Enum.reverse(atoms)}
      error -> error
    end
  end

  defp restore_atoms(_), do: {:error, :invalid_delegation_capability_evidence}

  defp existing_atom(value) when is_binary(value) do
    {:ok, String.to_existing_atom(value)}
  rescue
    ArgumentError -> :error
  end

  defp existing_atom(_), do: :error
  defp known_atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp source(snapshot) do
    %{
      "availability" => Atom.to_string(snapshot.availability),
      "kind" => Atom.to_string(snapshot.source.kind),
      "version" => snapshot.source.version,
      "observed_at" =>
        snapshot.source.observed_at && DateTime.to_iso8601(snapshot.source.observed_at)
    }
  end

  defp public_models?(models),
    do:
      Enum.all?(models, fn {id, values} ->
        present_string?(id) and is_list(values) and Enum.all?(values, &present_string?/1) and
          length(values) == length(Enum.uniq(values))
      end)

  defp model_ownership?(profiles, models) do
    profile_ids = profiles |> Enum.map(& &1.identity.id) |> MapSet.new()
    MapSet.subset?(models |> Map.keys() |> MapSet.new(), profile_ids)
  end

  defp present_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp public_reason(reason) when is_atom(reason) or is_nil(reason), do: reason

  defp public_reason(_reason), do: :capability_discovery_failed
end
