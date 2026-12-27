defmodule Stateagent.Test.ObservatoryCapabilityCatalog do
  @moduledoc false

  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source

  def capabilities(runner_id, opts) do
    config = Application.get_env(:stateagent, :observatory_capability_test, %{})

    if owner = config[:owner] do
      send(owner, {:capability_requested, runner_id, self(), opts})
    end

    case get_in(config, [:results, runner_id]) do
      {:block, default} ->
        receive do
          {:capability_result, result} -> result
        after
          5_000 -> default
        end

      nil ->
        {:ok, available(runner_id)}

      result ->
        result
    end
  end

  def available(runner_id, opts \\ []) do
    model_ids = Keyword.get(opts, :model_ids, default_model_ids(runner_id))
    model_metadata = Keyword.get(opts, :model_metadata, %{})
    default_model_id = Keyword.get(opts, :default_model_id, List.first(model_ids))
    permission_modes = Keyword.get(opts, :permission_modes, default_permission_modes(runner_id))

    default_permission_mode_id =
      Keyword.get(
        opts,
        :default_permission_mode_id,
        permission_modes |> List.first() |> then(& &1.id)
      )

    source_kind = Keyword.get(opts, :source_kind, :discovered)

    {:ok, source} =
      Source.new(
        kind: source_kind,
        version: "test-catalog-v1",
        observed_at: ~U[2026-08-27 13:00:00Z],
        raw: %{"secret_provider_catalog" => true}
      )

    models =
      Enum.map(model_ids, fn id ->
        {:ok, model} =
          Model.new(
            id: id,
            label: model_label(runner_id, id),
            provider_value: model_provider_value(runner_id, id),
            metadata: Map.get(model_metadata, id, %{})
          )

        model
      end)

    {:ok, capabilities} =
      Capabilities.new(
        runner_id: runner_id,
        provider_id: "#{runner_id}-provider",
        availability: :available,
        source: source,
        models: models,
        permission_modes: permission_modes,
        metadata: %{
          provider_defaults: %{
            model_id: default_model_id,
            permission_mode_id: default_permission_mode_id
          }
        }
      )

    capabilities
  end

  def stale(runner_id) do
    runner_id
    |> available()
    |> Capabilities.mark_stale(:test_refresh_failed)
  end

  def unavailable(runner_id) do
    {:ok, source} = Source.new(kind: :unknown, version: "test-unavailable-v1")

    Capabilities.unavailable(runner_id,
      source: source,
      reason: {:executable_not_found, runner_id}
    )
  end

  defp default_model_ids("native"),
    do: [ChatCompletions.default_model(), "accounts/test/models/native-fast"]

  defp default_model_ids(runner_id), do: ["#{runner_id}/alpha", "#{runner_id}/beta"]

  defp default_permission_modes("native") do
    [
      permission_mode!(
        "operator-approval",
        "Operator approval",
        "Unrestricted command execution waits for an operator decision.",
        :unrestricted,
        :prompt,
        :prompt,
        :required
      )
    ]
  end

  defp default_permission_modes("claude") do
    [
      permission_mode!(
        "plan",
        "Plan only",
        "Plans without making workspace changes.",
        :read_only,
        :denied,
        :provider_managed,
        :none
      ),
      permission_mode!(
        "accept-edits",
        "Accept edits",
        "May apply workspace edits while prompting for guarded commands.",
        :workspace_write,
        :prompt,
        :provider_managed,
        :required
      )
    ]
  end

  defp default_permission_modes("codex") do
    [
      permission_mode!(
        "workspace-write",
        "Workspace write",
        "May write in the workspace and request approval for broader access.",
        :workspace_write,
        :prompt,
        :provider_managed,
        :required
      ),
      permission_mode!(
        "unrestricted",
        "Unrestricted",
        "May bypass sandboxing and approvals.",
        :unrestricted,
        :allowed,
        :allowed,
        :none
      )
    ]
  end

  defp default_permission_modes("opencode") do
    [
      permission_mode!(
        "provider-managed",
        "OpenCode managed",
        "Uses the permission rules configured on this OpenCode instance.",
        :provider_managed,
        :provider_managed,
        :provider_managed,
        :none
      )
    ]
  end

  defp default_permission_modes(runner_id) do
    [
      permission_mode!(
        "#{runner_id}/safe",
        "Safe",
        "A test-only read-only mode.",
        :read_only,
        :denied,
        :denied,
        :none
      )
    ]
  end

  defp permission_mode!(id, label, description, filesystem, commands, network, confirmation) do
    {:ok, mode} =
      PermissionMode.new(
        id: id,
        label: label,
        description: description,
        provider_value: permission_provider_value(id),
        filesystem: filesystem,
        commands: commands,
        network: network,
        confirmation: confirmation
      )

    mode
  end

  defp model_label("native", id) do
    if id == ChatCompletions.default_model(),
      do: "Native Default",
      else: model_label("runner", id)
  end

  defp model_label(runner_id, id),
    do: "#{String.capitalize(runner_id)} #{List.last(String.split(id, "/"))}"

  defp model_provider_value("opencode", id) do
    [provider_id, model_id] = String.split(id, "/", parts: 2)
    %{"providerID" => provider_id, "modelID" => model_id}
  end

  defp model_provider_value(_runner_id, id), do: id

  defp permission_provider_value("operator-approval"), do: :operator_approval
  defp permission_provider_value("plan"), do: "plan"
  defp permission_provider_value("accept-edits"), do: "acceptEdits"

  defp permission_provider_value("workspace-write"),
    do: %{sandbox: "workspace-write", approval_policy: "on-request"}

  defp permission_provider_value("unrestricted"),
    do: %{sandbox: "danger-full-access", approval_policy: "never", bypass: true}

  defp permission_provider_value("provider-managed"), do: nil
  defp permission_provider_value(id), do: %{opaque: "permission-value-for-#{id}"}
end
