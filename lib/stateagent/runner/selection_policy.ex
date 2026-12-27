defmodule Stateagent.Runner.SelectionPolicy do
  @moduledoc """
  Resolves and restores provider-neutral session selections.

  Fresh resolution applies one deterministic order independently to models and
  permission modes: session override, runner default, harness default, then an
  explicitly advertised provider default. The first configured candidate is
  authoritative and `Stateagent.Runner.Selection` validates it fail closed.

  Restoration does not consult mutable defaults. It reloads the exact effective
  public ids and sources persisted on the original `session.started`, then
  validates those selections and their non-secret semantic fingerprint against
  a fresh capability snapshot. Unsupported, unavailable, unknown, stale, or
  semantically remapped values therefore stop restoration instead of silently
  changing model or permission policy. Schema-v1 snapshots that predate the
  fingerprint retain their explicit historical id/source-only compatibility.

  Provider defaults may be advertised in capability metadata as
  `%{provider_defaults: %{model_id: id, permission_mode_id: id}}` (string keys
  are also accepted). A missing candidate fails closed. The sole compatibility
  escape hatch is an *available* snapshot that explicitly declares
  `%{nil_selection_compatibility: %{model: :provider_owned}}` (or
  `permission_mode: :provider_owned`) for a runner whose provider historically
  owns that omitted choice. Unknown, unavailable, and stale snapshots can never
  use that escape hatch.
  """

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.Selection
  alias Stateagent.Runner.SelectionDefaults
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Runner.SelectionFingerprint
  alias Stateagent.Selections.Snapshot
  alias Stateagent.Workspaces.Workspace

  @enforce_keys [:runner, :runner_id, :requested]
  defstruct [:runner, :runner_id, :requested, :model, :permission_mode, :semantic_fingerprint]

  @type t :: %__MODULE__{
          runner: module(),
          runner_id: String.t(),
          requested: RequestedSelections.t(),
          model: Selection.t() | nil,
          permission_mode: Selection.t() | nil,
          semantic_fingerprint: SelectionFingerprint.public_fingerprint()
        }

  @type stored :: %{
          required(:schema_version) => 1 | 2,
          required(:runner_id) => String.t(),
          required(:requested) => RequestedSelections.t(),
          required(:model) => Selection.choice() | nil,
          required(:permission_mode) => Selection.choice() | nil,
          required(:semantic_fingerprint) => SelectionFingerprint.public_fingerprint() | nil
        }

  @doc """
  Resolves a fresh session using durable defaults and current capabilities.

  Callers that already loaded a provider-neutral snapshot may pass it as
  `:capabilities`. The runner id is still validated, and no provider values are
  interpreted; this avoids repeating a volatile probe for read-only previews.
  """
  @spec resolve(module(), RequestedSelections.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def resolve(runner, %RequestedSelections{} = requested, opts \\ []) when is_atom(runner) do
    with {:ok, capabilities} <- capabilities(runner, opts),
         :ok = notify(opts, :capabilities, capabilities),
         runner_default = SelectionDefaults.get_runner_default(capabilities.runner_id),
         harness_default = SelectionDefaults.get_harness_default(capabilities.runner_id),
         {:ok, model} <-
           resolve_fresh(
             capabilities,
             :model,
             requested.model_id,
             runner_default,
             harness_default
           ),
         :ok = notify(opts, {:validated, :model}, {:ok, model}),
         {:ok, permission_mode} <-
           resolve_fresh(
             capabilities,
             :permission_mode,
             requested.permission_mode_id,
             runner_default,
             harness_default
           ),
         :ok = notify(opts, {:validated, :permission_mode}, {:ok, permission_mode}) do
      {:ok, build_policy(runner, capabilities, requested, model, permission_mode)}
    else
      {:error, %SelectionError{kind: kind} = error} ->
        notify(opts, {:validated, kind}, {:error, error})
        {:error, error}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Revalidates the exact persisted ids and sources against current capabilities."
  @spec restore(module(), stored(), keyword()) :: {:ok, t()} | {:error, term()}
  def restore(runner, stored, opts \\ []) when is_atom(runner) and is_map(stored) do
    with {:ok, capabilities} <- capabilities(runner, opts),
         :ok = notify(opts, :capabilities, capabilities),
         :ok <- validate_runner_id(capabilities.runner_id, stored.runner_id),
         {:ok, model} <- revalidate(capabilities, :model, stored.model),
         :ok = notify(opts, {:validated, :model}, {:ok, model}),
         {:ok, permission_mode} <-
           revalidate(capabilities, :permission_mode, stored.permission_mode),
         :ok = notify(opts, {:validated, :permission_mode}, {:ok, permission_mode}) do
      policy = build_policy(runner, capabilities, stored.requested, model, permission_mode)

      with :ok <-
             Snapshot.verify_restored_fingerprint(
               stored.schema_version,
               stored.semantic_fingerprint,
               policy
             ) do
        {:ok, policy}
      end
    else
      {:error, %SelectionError{kind: kind} = error} ->
        notify(opts, {:validated, kind}, {:error, error})
        {:error, error}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Loads the first versioned session selection snapshot from an event log."
  @spec load_session([Stateagent.Events.Event.t()]) ::
          :legacy | {:ok, stored()} | {:error, term()}
  defdelegate load_session(events), to: Snapshot

  @doc "Serializes public ids, sources, and a non-secret semantic fingerprint."
  @spec to_event_payload(t()) :: map()
  defdelegate to_event_payload(policy), to: Snapshot

  @doc "Fails closed when a fresh resolution differs from a public pre-launch preview."
  @spec verify_expected(t(), map() | nil) :: :ok | {:error, term()}
  def verify_expected(%__MODULE__{}, nil), do: :ok

  def verify_expected(%__MODULE__{} = policy, expected) when is_map(expected) do
    actual = to_event_payload(policy)

    if actual == expected,
      do: :ok,
      else: {:error, {:selection_preview_changed, Snapshot.public_expected(expected), actual}}
  end

  def verify_expected(%__MODULE__{} = policy, expected) do
    {:error, {:invalid_expected_selections, policy.runner_id, expected_type(expected)}}
  end

  @doc """
  Returns the exact opaque values for the runner adapter that owns them.

  This is intentionally an adapter-boundary operation: provider values are
  never serialized into session events, and a policy resolved for one runner
  cannot be consumed by another runner.
  """
  @spec provider_values(keyword(), String.t()) ::
          {:ok, %{model: term(), permission_mode: term()}} | {:error, term()}
  def provider_values(opts, runner_id) when is_list(opts) and is_binary(runner_id) do
    case Keyword.get(opts, :selections) do
      %__MODULE__{runner_id: ^runner_id} = policy ->
        {:ok,
         %{
           model: provider_value(policy.model),
           permission_mode: provider_value(policy.permission_mode)
         }}

      %__MODULE__{runner_id: actual} ->
        {:error, {:selection_policy_runner_mismatch, runner_id, actual}}

      nil ->
        {:error, {:selection_policy_required, runner_id}}

      other ->
        {:error, {:invalid_selection_policy, runner_id, other}}
    end
  end

  @doc "Whether the effective permission mode requires deliberate acknowledgement."
  @spec confirmation_required?(t()) :: boolean()
  defdelegate confirmation_required?(policy), to: Snapshot

  @doc "Builds the exact public context a caller deliberately acknowledges."
  @spec permission_acknowledgement(t(), Workspace.t()) :: map()
  def permission_acknowledgement(%__MODULE__{} = policy, %Workspace{} = workspace) do
    %{
      "schema_version" => 1,
      "runner_id" => policy.runner_id,
      "permission_mode_id" => effective_id(policy.permission_mode),
      "semantic_fingerprint" => policy.semantic_fingerprint,
      "workspace" => %{
        "session_id" => workspace.session_id,
        "kind" => Atom.to_string(workspace.kind),
        "path" => workspace.path,
        "project_id" => workspace.project_id
      }
    }
  end

  @doc "Enforces acknowledgement for broad modes at the public launch boundary."
  @spec verify_permission_acknowledgement(t(), Workspace.t(), map() | nil) ::
          :ok | {:error, term()}
  def verify_permission_acknowledgement(%__MODULE__{} = policy, %Workspace{} = workspace, given) do
    if confirmation_required?(policy) do
      expected = permission_acknowledgement(policy, workspace)

      cond do
        is_nil(given) -> {:error, {:permission_acknowledgement_required, expected}}
        given == expected -> :ok
        true -> {:error, {:permission_acknowledgement_invalid, expected}}
      end
    else
      :ok
    end
  end

  defp resolve_fresh(capabilities, kind, requested_id, runner_default, harness_default) do
    with {:ok, provider_default_id} <- provider_default_id(capabilities, kind) do
      requested = choice(requested_id, :session_override)

      fallbacks = [
        choice(default_id(runner_default, kind), :runner_default),
        choice(default_id(harness_default, kind), :harness_default),
        choice(provider_default_id, :provider_default)
      ]

      if is_nil(requested) and Enum.all?(fallbacks, &is_nil/1) do
        resolve_missing_selection(capabilities, kind)
      else
        Selection.resolve(capabilities, kind, requested, fallbacks)
      end
    end
  end

  defp provider_value(nil), do: nil
  defp provider_value(%Selection{} = selection), do: Selection.provider_value(selection)

  defp resolve_missing_selection(%Capabilities{availability: availability} = capabilities, kind)
       when availability != :available do
    code =
      case availability do
        :unknown -> :capabilities_unknown
        :unavailable -> :capabilities_unavailable
        :stale -> :capabilities_stale
      end

    {:error,
     SelectionError.build(code,
       kind: kind,
       runner_id: capabilities.runner_id,
       requested: nil,
       availability: availability,
       available: [],
       details: %{reason: capabilities.reason, missing_selection: true}
     )}
  end

  defp resolve_missing_selection(%Capabilities{} = capabilities, kind) do
    compatibility =
      capabilities.metadata
      |> Map.get(
        :nil_selection_compatibility,
        Map.get(capabilities.metadata, "nil_selection_compatibility", %{})
      )

    owner =
      if is_map(compatibility),
        do: Map.get(compatibility, kind, Map.get(compatibility, Atom.to_string(kind))),
        else: nil

    if owner in [:provider_owned, "provider_owned"] do
      {:ok, nil}
    else
      available =
        capabilities
        |> Capabilities.list(kind)
        |> Enum.filter(&(&1.availability == :available))
        |> Enum.map(& &1.id)

      {:error,
       SelectionError.build(:selection_required,
         kind: kind,
         runner_id: capabilities.runner_id,
         requested: nil,
         availability: capabilities.availability,
         available: available,
         details: %{compatibility: :not_declared}
       )}
    end
  end

  defp revalidate(capabilities, kind, nil), do: resolve_missing_selection(capabilities, kind)

  defp revalidate(capabilities, kind, choice),
    do: Selection.resolve(capabilities, kind, choice, [])

  defp capabilities(runner, opts) do
    {provided_capabilities, runner_opts} = Keyword.pop(opts, :capabilities)
    {capability_loader, runner_opts} = Keyword.pop(runner_opts, :capability_loader)

    result =
      case provided_capabilities do
        %Capabilities{} = capabilities ->
          {:ok, capabilities}

        nil ->
          load_capabilities(runner, capability_loader, runner_opts)

        other ->
          {:ok, other}
      end

    with {:ok, %Capabilities{} = capabilities} <- result,
         :ok <- validate_catalog_id(runner, capabilities.runner_id) do
      {:ok, capabilities}
    else
      {:ok, other} -> {:error, {:invalid_capabilities, other}}
      {:error, _reason} = error -> error
    end
  end

  defp runner_capabilities(runner, opts), do: runner.capabilities(opts)

  defp load_capabilities(runner, nil, opts) do
    if Code.ensure_loaded?(runner) and function_exported?(runner, :capabilities, 1),
      do: runner_capabilities(runner, opts),
      else: {:error, {:invalid_runner, runner}}
  end

  defp load_capabilities(runner, loader, opts) when is_atom(loader) do
    with {:ok, runner_id} <- loader_runner_id(runner),
         true <- Code.ensure_loaded?(loader) and function_exported?(loader, :capabilities, 2) do
      loader.capabilities(runner_id, opts)
    else
      :error -> {:error, {:invalid_capability_loader_runner, runner}}
      false -> {:error, {:invalid_capability_loader, loader}}
    end
  end

  defp load_capabilities(_runner, loader, _opts),
    do: {:error, {:invalid_capability_loader, loader}}

  defp loader_runner_id(runner) do
    case Catalog.public_id(runner) do
      {:ok, runner_id} -> {:ok, runner_id}
      :error -> :error
    end
  end

  defp validate_catalog_id(runner, runner_id) do
    case Catalog.public_id(runner) do
      {:ok, ^runner_id} -> :ok
      {:ok, expected} -> {:error, {:runner_id_mismatch, expected, runner_id}}
      :error -> :ok
    end
  end

  defp validate_runner_id(runner_id, runner_id), do: :ok

  defp validate_runner_id(actual, stored),
    do: {:error, {:runner_id_mismatch, stored, actual}}

  defp default_id(nil, _kind), do: nil
  defp default_id(default, :model), do: default.model_id
  defp default_id(default, :permission_mode), do: default.permission_mode_id

  defp provider_default_id(%Capabilities{metadata: metadata, runner_id: runner_id}, kind) do
    defaults = Map.get(metadata, :provider_defaults, Map.get(metadata, "provider_defaults", %{}))
    key = if kind == :model, do: :model_id, else: :permission_mode_id

    value =
      if is_map(defaults),
        do: Map.get(defaults, key, Map.get(defaults, Atom.to_string(key))),
        else: defaults

    if is_nil(value) or (is_binary(value) and String.trim(value) != "") do
      {:ok, value}
    else
      {:error,
       SelectionError.build(:invalid_selection,
         kind: kind,
         runner_id: runner_id,
         requested: nil,
         available: [],
         details: %{source: :provider_default, value: value}
       )}
    end
  end

  defp choice(nil, _source), do: nil
  defp choice(id, source), do: Selection.choice(id, source)

  defp notify(opts, stage, value) do
    case Keyword.get(opts, :selection_observer) do
      observer when is_function(observer, 2) ->
        observer.(stage, value)
        :ok

      _other ->
        :ok
    end
  end

  defp build_policy(runner, capabilities, requested, model, permission_mode) do
    %__MODULE__{
      runner: runner,
      runner_id: capabilities.runner_id,
      requested: requested,
      model: model,
      permission_mode: permission_mode,
      semantic_fingerprint: SelectionFingerprint.build(capabilities, model, permission_mode)
    }
  end

  defp effective_id(nil), do: nil
  defp effective_id(%Selection{effective: effective}), do: effective.id

  defp expected_type(value) when is_list(value), do: :list
  defp expected_type(value) when is_binary(value), do: :string
  defp expected_type(value) when is_atom(value), do: :atom
  defp expected_type(_value), do: :other
end
