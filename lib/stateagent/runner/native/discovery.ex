defmodule Stateagent.Runner.Native.Discovery do
  @moduledoc """
  OpenAI-compatible model discovery for the native runner.

  The configured provider's `GET /models` response is treated as opaque wire
  data except for documented model identifiers and labels. If that endpoint is
  absent or unusable, the configured default model remains a deliberate,
  trustworthy one-entry fallback because the native loop already uses that
  exact identifier.
  """

  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.CapabilityDiscovery

  @runner_id "native"
  @provider_id "openai-compatible"
  @protocol_version "openai-models-v1"
  @fallback_version "native-config-v1"
  @default_base_url "https://api.fireworks.ai/inference/v1"

  @spec capabilities(keyword()) :: {:ok, Capabilities.t()} | {:error, term()}
  def capabilities(opts \\ []) do
    CapabilityDiscovery.load(
      @runner_id,
      opts,
      &discover(&1, opts),
      &fallback(&1, &2, opts)
    )
  end

  defp discover(observed_at, opts) do
    config = Application.get_env(:stateagent, :llm, [])
    base_url = Keyword.get(opts, :base_url, config[:base_url] || @default_base_url)
    api_key = Keyword.get(opts, :api_key) || config[:api_key]

    if is_nil(api_key) do
      {:error, :missing_api_key}
    else
      request_opts =
        [
          base_url: base_url,
          url: "/models",
          method: :get,
          headers: authorization(api_key),
          receive_timeout: 3_000,
          retry: false
        ]
        |> Keyword.merge(configured_req_options(config))
        |> Keyword.merge(Keyword.get(opts, :req_options, []))

      with {:ok, %Req.Response{status: status, body: body}} when status in 200..299 <-
             Req.request(request_opts),
           body = without_volatile_fields(body),
           {:ok, entries} <- model_entries(body),
           {:ok, models} <- normalize_models(entries),
           false <- models == [] do
        source = source!(:discovered, @protocol_version, observed_at, body)
        default_model = Keyword.get(opts, :default_model, ChatCompletions.default_model())

        capabilities(
          :available,
          source,
          models,
          permission_modes(),
          provider_defaults(models, default_model),
          nil
        )
      else
        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:http_error, status, body}}

        {:error, reason} ->
          {:error, reason}

        true ->
          {:error, :empty_models}
      end
    end
  end

  defp fallback(reason, observed_at, opts) do
    default_model = Keyword.get(opts, :default_model, ChatCompletions.default_model())
    model = model!(default_model, label(default_model), default_model, %{fallback: true})

    source =
      source!(:curated, @fallback_version, observed_at, failure_raw(reason), %{
        discovery_error: reason,
        fallback: :configured_default
      })

    capabilities(
      :available,
      source,
      [model],
      permission_modes(),
      %{model_id: model.id, permission_mode_id: "operator-approval"},
      {:using_curated_fallback, reason}
    )
  end

  # Some servers, such as llama.cpp and vLLM, answer each request with a new
  # `created` time or permission id. The body is part of the selection
  # fingerprint, so an approval would never match the launch.
  defp without_volatile_fields(%{"data" => entries} = body) when is_list(entries) do
    Map.put(body, "data", Enum.map(entries, &drop_volatile/1))
  end

  defp without_volatile_fields(body), do: body

  defp drop_volatile(%{} = entry), do: Map.drop(entry, ["created", "permission"])
  defp drop_volatile(entry), do: entry

  defp model_entries(%{"data" => entries}) when is_list(entries), do: {:ok, entries}
  defp model_entries(%{data: entries}) when is_list(entries), do: {:ok, entries}
  defp model_entries(body), do: {:error, {:malformed_models_response, body}}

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

  defp normalize_model(%{"id" => id} = entry) when is_binary(id) and id != "" do
    {:ok, model!(id, model_label(entry, id), id, Map.drop(entry, ["id"]))}
  end

  defp normalize_model(%{id: id} = entry) when is_binary(id) and id != "" do
    {:ok, model!(id, model_label(entry, id), id, Map.drop(entry, [:id]))}
  end

  defp normalize_model(entry), do: {:error, {:malformed_model, entry}}

  defp model_label(entry, id) do
    Map.get(entry, "display_name") || Map.get(entry, :display_name) ||
      Map.get(entry, "name") || Map.get(entry, :name) || label(id)
  end

  defp label(id) do
    id
    |> String.split("/")
    |> List.last()
    |> String.replace(~r/[-_]+/, " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp permission_modes do
    [
      permission_mode!(
        "operator-approval",
        "Operator approval",
        "Read/list tools run directly; unrestricted command execution waits for an operator decision.",
        :operator_approval,
        :unrestricted,
        :prompt,
        :prompt,
        :required
      )
    ]
  end

  defp provider_defaults(models, default_model) do
    defaults = %{permission_mode_id: "operator-approval"}

    if Enum.any?(models, &(&1.id == default_model)),
      do: Map.put(defaults, :model_id, default_model),
      else: defaults
  end

  defp capabilities(availability, source, models, modes, defaults, reason) do
    Capabilities.new(
      runner_id: @runner_id,
      provider_id: @provider_id,
      availability: availability,
      source: source,
      reason: reason,
      models: models,
      permission_modes: modes,
      metadata: %{provider_defaults: defaults}
    )
  end

  defp model!(id, label, provider_value, metadata) do
    {:ok, model} =
      Model.new(id: id, label: label, provider_value: provider_value, metadata: metadata)

    model
  end

  defp permission_mode!(
         id,
         label,
         description,
         provider_value,
         filesystem,
         commands,
         network,
         confirmation
       ) do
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

  defp authorization(api_key), do: [{"authorization", "Bearer " <> api_key}]

  # Discovery is part of the same configured provider boundary as chat
  # completions. In particular, test environments install Req.Test through
  # `:plug`; omitting it here would let an ordinary Agent launch probe the live
  # `/models` endpoint before the request client itself reaches its stub.
  defp configured_req_options(config) do
    config
    |> Keyword.get(:req_options, [])
    |> then(fn req_options ->
      if plug = config[:plug], do: Keyword.put_new(req_options, :plug, plug), else: req_options
    end)
  end

  defp failure_raw({:http_error, _status, body}), do: body
  defp failure_raw({:malformed_models_response, body}), do: body
  defp failure_raw({:malformed_model, entry}), do: entry
  defp failure_raw(_reason), do: nil
end
