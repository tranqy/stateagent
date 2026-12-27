defmodule Stateagent.Runner.OpenCode.Discovery do
  @moduledoc """
  Instance-scoped capability discovery for an OpenCode server.

  OpenCode is multi-provider, so no cross-provider model fallback is invented.
  A live `/config/providers` catalog is normalized to public
  `provider/model` ids while each exact `%{providerID, modelID}` selector is
  retained for the adapter. When the instance cannot be queried and no prior
  snapshot exists, capabilities remain explicitly unknown.
  """

  alias Stateagent.Redaction
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.CapabilityDiscovery

  @runner_id "opencode"
  @protocol_version "opencode-config-providers-v1"
  @fallback_version "opencode-instance-required-v1"
  @default_base_url "http://127.0.0.1:4096"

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
    base_url = opts |> Keyword.get(:base_url, @default_base_url) |> String.trim_trailing("/")
    directory = workspace_path(opts)
    req_options = Keyword.get(opts, :req_options, [])

    with {:ok, %Req.Response{status: status, body: catalog}} when status in 200..299 <-
           Req.get(
             [
               url: base_url <> "/config/providers",
               params: [directory: directory],
               receive_timeout: 1_000,
               retry: false
             ] ++
               req_options
           ),
         {:ok, entries} <- catalog_entries(catalog),
         {:ok, models} <- normalize_catalog(entries),
         false <- models == [] do
      config = fetch_config(base_url, directory, req_options)
      raw = %{"catalog" => sanitize_evidence(catalog), "config" => config_evidence(config)}
      source = source!(:discovered, server_version(catalog), observed_at, raw)

      Capabilities.new(
        runner_id: @runner_id,
        provider_id: nil,
        availability: :available,
        source: source,
        models: models,
        permission_modes: permission_modes(),
        metadata: %{provider_defaults: provider_defaults(models, config)}
      )
    else
      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, sanitize_discovery_reason({:http_error, status, body})}

      {:error, reason} ->
        {:error, sanitize_discovery_reason(reason)}

      true ->
        {:error, :empty_models}
    end
  end

  defp fallback(reason, observed_at) do
    safe_reason = sanitize_discovery_reason(reason)

    source =
      source!(:curated, @fallback_version, observed_at, sanitize_evidence(failure_raw(reason)), %{
        discovery_error: safe_reason,
        fallback: :no_cross_provider_guess
      })

    {:ok,
     Capabilities.unknown(@runner_id,
       source: source,
       reason: {:instance_catalog_unavailable, safe_reason},
       metadata: %{recovery: :start_or_connect_opencode}
     )}
  end

  defp catalog_entries(%{"providers" => providers}) when is_list(providers),
    do: {:ok, providers}

  defp catalog_entries(body), do: {:error, {:malformed_provider_catalog, body}}

  defp normalize_catalog(providers) do
    providers
    |> Enum.reduce_while({:ok, []}, fn provider, {:ok, models} ->
      case normalize_provider(provider) do
        {:ok, provider_models} -> {:cont, {:ok, models ++ provider_models}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, models} -> {:ok, Enum.uniq_by(models, & &1.id)}
      error -> error
    end
  end

  defp normalize_provider(%{"id" => provider_id, "models" => models})
       when is_binary(provider_id) and provider_id != "" do
    normalize_provider_models(provider_id, models)
  end

  defp normalize_provider(provider), do: {:error, {:malformed_provider, provider}}

  defp normalize_provider_models(provider_id, models) when is_map(models) do
    models
    |> Enum.map(fn {model_id, metadata} ->
      normalize_model(provider_id, model_id, metadata)
    end)
    |> collect_models()
  end

  defp normalize_provider_models(provider_id, models) when is_list(models) do
    models
    |> Enum.map(fn
      %{"id" => model_id} = metadata -> normalize_model(provider_id, model_id, metadata)
      model -> {:error, {:malformed_model, provider_id, model}}
    end)
    |> collect_models()
  end

  defp normalize_provider_models(provider_id, models),
    do: {:error, {:malformed_models, provider_id, models}}

  defp normalize_model(provider_id, model_id, metadata)
       when is_binary(model_id) and model_id != "" and is_map(metadata) do
    label = metadata["name"] || metadata["displayName"] || model_id
    public_id = provider_id <> "/" <> model_id
    provider_value = %{"providerID" => provider_id, "modelID" => model_id}

    case Model.new(
           id: public_id,
           label: label,
           provider_value: provider_value,
           metadata: metadata |> sanitize_evidence() |> Map.put("providerID", provider_id)
         ) do
      {:ok, model} -> {:ok, model}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_model(provider_id, model_id, metadata),
    do: {:error, {:malformed_model, provider_id, model_id, metadata}}

  defp collect_models(results) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, model}, {:ok, models} -> {:cont, {:ok, [model | models]}}
      {:error, reason}, _acc -> {:halt, {:error, reason}}
    end)
    |> case do
      {:ok, models} -> {:ok, Enum.reverse(models)}
      error -> error
    end
  end

  defp fetch_config(base_url, directory, req_options) do
    case Req.get(
           [
             url: base_url <> "/config",
             params: [directory: directory],
             receive_timeout: 1_000,
             retry: false
           ] ++
             req_options
         ) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        body

      {:ok, %Req.Response{status: status}} ->
        %{"error" => %{"status" => status}}

      {:error, _reason} ->
        %{"error" => %{"transport" => "unavailable"}}
    end
  end

  # `/config` may contain credentials, provider headers, hooks, and unrelated
  # runtime settings. Model discovery needs only the configured model selector,
  # so Source.raw retains that exact non-secret evidence and nothing else.
  defp config_evidence(%{"model" => model}) when is_binary(model), do: %{"model" => model}

  defp config_evidence(%{
         "model" => %{"providerID" => provider, "modelID" => model} = selector
       })
       when is_binary(provider) and is_binary(model) do
    %{"model" => Map.take(selector, ["providerID", "modelID"])}
  end

  defp config_evidence(%{"error" => error}), do: %{"error" => error}
  defp config_evidence(_config), do: %{}

  # Provider/model catalogs are useful exact wire evidence, but provider
  # objects can also embed auth material. Drop credential-bearing fields at
  # every depth (the unified redaction module's drop policy) while retaining
  # all remaining catalog data verbatim.
  defp sanitize_evidence(value), do: Redaction.redact(value, sensitive: :drop)

  defp sanitize_discovery_reason({:http_error, status, body}),
    do: {:http_error, status, sanitize_evidence(body)}

  defp sanitize_discovery_reason({:malformed_provider_catalog, body}),
    do: {:malformed_provider_catalog, sanitize_evidence(body)}

  defp sanitize_discovery_reason({:malformed_provider, provider}),
    do: {:malformed_provider, sanitize_evidence(provider)}

  defp sanitize_discovery_reason({:malformed_models, provider, models}),
    do: {:malformed_models, provider, sanitize_evidence(models)}

  defp sanitize_discovery_reason({:malformed_model, provider, model}),
    do: {:malformed_model, provider, sanitize_evidence(model)}

  defp sanitize_discovery_reason({:malformed_model, provider, id, metadata}),
    do: {:malformed_model, provider, id, sanitize_evidence(metadata)}

  defp sanitize_discovery_reason(reason), do: reason

  defp provider_defaults(models, config) do
    with model_ref when is_binary(model_ref) <- configured_model(config),
         true <- Enum.any?(models, &(&1.id == model_ref)) do
      %{model_id: model_ref, permission_mode_id: "provider-managed"}
    else
      _other -> %{permission_mode_id: "provider-managed"}
    end
  end

  defp configured_model(%{"model" => model}) when is_binary(model), do: model

  defp configured_model(%{"model" => %{"providerID" => provider, "modelID" => model}})
       when is_binary(provider) and is_binary(model),
       do: provider <> "/" <> model

  defp configured_model(_config), do: nil

  defp permission_modes do
    {:ok, mode} =
      PermissionMode.new(
        id: "provider-managed",
        label: "OpenCode managed",
        description: "Use the permission rules configured on this OpenCode instance.",
        provider_value: nil,
        filesystem: :provider_managed,
        commands: :provider_managed,
        network: :provider_managed,
        confirmation: :none
      )

    [mode]
  end

  defp server_version(%{"version" => version}) when is_binary(version), do: version
  defp server_version(_catalog), do: @protocol_version

  defp workspace_path(opts) do
    case Keyword.get(opts, :workspace) do
      %{path: path} when is_binary(path) -> path
      _other -> Keyword.get(opts, :directory, File.cwd!())
    end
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

  defp failure_raw({:http_error, _status, body}), do: body
  defp failure_raw({:malformed_provider_catalog, body}), do: body
  defp failure_raw({:malformed_provider, provider}), do: provider
  defp failure_raw({:malformed_models, _provider, models}), do: models
  defp failure_raw({:malformed_model, _provider, model}), do: model
  defp failure_raw({:malformed_model, _provider, _id, metadata}), do: metadata
  defp failure_raw(_reason), do: nil
end
