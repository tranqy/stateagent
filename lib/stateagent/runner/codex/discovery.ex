defmodule Stateagent.Runner.Codex.Discovery do
  @moduledoc """
  Capability discovery for Codex through its app-server `model/list` method.

  App-server fields remain raw in `Source.raw`; only picker ids, display names,
  exact `model` invocation values, and the advertised default are normalized.
  Permission modes are curated from the installed CLI's explicit sandbox and
  approval-policy combinations.
  """

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.CapabilityDiscovery
  alias Stateagent.Runner.Codex.AppServerProbe

  @runner_id "codex"
  @provider_id "openai"
  @fallback_version "codex-models-v1"

  @spec capabilities(keyword()) :: {:ok, Capabilities.t()} | {:error, term()}
  def capabilities(opts \\ []) do
    CapabilityDiscovery.load(
      @runner_id,
      opts,
      &discover(&1, opts),
      &fallback(&1, &2)
    )
  end

  defp discover(observed_at, opts) do
    probe = Keyword.get(opts, :codex_probe, AppServerProbe)

    with {:ok, %{response: response} = result} <- probe.models(opts),
         {:ok, entries} <- model_entries(response),
         {:ok, models} <- normalize_models(entries),
         false <- models == [] do
      version = result.version || "codex-app-server"
      source = source!(:discovered, version, observed_at, result.raw)

      Capabilities.new(
        runner_id: @runner_id,
        provider_id: @provider_id,
        availability: :available,
        source: source,
        models: models,
        permission_modes: permission_modes(),
        metadata: %{provider_defaults: provider_defaults(models)}
      )
    else
      {:error, reason} -> {:error, reason}
      true -> {:error, :empty_models}
    end
  end

  defp fallback({:executable_not_found, _} = reason, observed_at) do
    source = source!(:unknown, nil, observed_at, nil, %{discovery_error: reason})

    {:ok,
     Capabilities.unavailable(@runner_id,
       provider_id: @provider_id,
       source: source,
       reason: reason
     )}
  end

  defp fallback(reason, observed_at) do
    source =
      source!(:curated, @fallback_version, observed_at, failure_raw(reason), %{
        discovery_error: reason,
        fallback: :stable_codex_cli_model
      })

    {:ok, model} =
      Model.new(
        id: "gpt-5.4",
        label: "GPT-5.4",
        provider_value: "gpt-5.4",
        metadata: %{fallback: true}
      )

    Capabilities.new(
      runner_id: @runner_id,
      provider_id: @provider_id,
      availability: :available,
      source: source,
      reason: {:using_curated_fallback, reason},
      models: [model],
      permission_modes: permission_modes(),
      metadata: %{}
    )
  end

  defp model_entries(%{"data" => entries}) when is_list(entries), do: {:ok, entries}
  defp model_entries(body), do: {:error, {:malformed_model_list, body}}

  defp normalize_models(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, models} ->
      case normalize_model(entry) do
        {:ok, model} -> {:cont, {:ok, [model | models]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, models} -> {:ok, models |> Enum.reverse() |> Enum.uniq_by(& &1.id)}
      error -> error
    end
  end

  defp normalize_model(%{"id" => id, "model" => value, "displayName" => label} = entry)
       when is_binary(id) and id != "" and is_binary(value) and value != "" and
              is_binary(label) and label != "" do
    {:ok, model} =
      Model.new(
        id: id,
        label: label,
        provider_value: value,
        metadata: Map.drop(entry, ["id", "model", "displayName"])
      )

    {:ok, model}
  end

  defp normalize_model(entry), do: {:error, {:malformed_model, entry}}

  defp provider_defaults(models) do
    case Enum.find(models, &Map.get(&1.metadata, "isDefault", false)) do
      nil -> %{}
      model -> %{model_id: model.id}
    end
  end

  defp permission_modes do
    [
      mode!(
        "read-only",
        "Read only",
        "Commands run in a read-only sandbox and may request approval.",
        %{sandbox: "read-only", approval_policy: "on-request"},
        :read_only,
        :prompt,
        :provider_managed,
        :required
      ),
      mode!(
        "workspace-write",
        "Workspace write",
        "Commands may write inside the workspace and request approval for broader access.",
        %{sandbox: "workspace-write", approval_policy: "on-request"},
        :workspace_write,
        :prompt,
        :provider_managed,
        :required
      ),
      mode!(
        "autonomous",
        "Autonomous workspace",
        "Commands run without approval inside the workspace sandbox.",
        %{sandbox: "workspace-write", approval_policy: "never"},
        :workspace_write,
        :allowed,
        :provider_managed,
        :none
      ),
      mode!(
        "unrestricted",
        "Unrestricted",
        "Codex bypasses approvals and sandboxing; use only inside an external sandbox.",
        %{sandbox: "danger-full-access", approval_policy: "never", bypass: true},
        :unrestricted,
        :allowed,
        :allowed,
        :none
      )
    ]
  end

  defp mode!(id, label, description, provider_value, filesystem, commands, network, confirmation) do
    {:ok, mode} =
      PermissionMode.new(
        id: id,
        label: label,
        description: description,
        provider_value: provider_value,
        filesystem: filesystem,
        commands: commands,
        network: network,
        confirmation: confirmation
      )

    mode
  end

  defp source!(kind, version, observed_at, raw, metadata \\ %{}) do
    {:ok, source} =
      Source.new(
        kind: kind,
        version: version,
        observed_at: observed_at,
        raw: raw,
        metadata: metadata
      )

    source
  end

  defp failure_raw({:app_server_timeout, lines}), do: lines
  defp failure_raw({:app_server_exit, _status, lines}), do: lines
  defp failure_raw({:app_server_owner_down, _reason, lines}), do: lines
  defp failure_raw({:app_server_line_limit, _maximum, lines}), do: lines
  defp failure_raw({:app_server_input_limit, _kind, lines}), do: lines
  defp failure_raw({:initialize_error, _error, lines}), do: lines
  defp failure_raw({:model_list_error, _error, lines}), do: lines
  defp failure_raw({:malformed_model_list, raw}), do: raw
  defp failure_raw({:malformed_model, raw}), do: raw
  defp failure_raw(_reason), do: nil
end
