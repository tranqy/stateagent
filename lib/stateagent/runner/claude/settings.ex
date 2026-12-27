defmodule Stateagent.Runner.Claude.Settings do
  @moduledoc """
  Reads only Claude Code model-selection settings needed by capability discovery.

  Settings files may also contain credentials and hook configuration. This module
  deliberately returns only `availableModels`, documented model environment
  variables, and a non-secret identity for each `modelOverrides` target;
  callers never receive or retain the rest of a settings document or a raw
  override target.
  """

  @model_environment_keys ~w(
    ANTHROPIC_MODEL
    ANTHROPIC_DEFAULT_MODEL
    ANTHROPIC_DEFAULT_FABLE_MODEL
    ANTHROPIC_DEFAULT_OPUS_MODEL
    ANTHROPIC_DEFAULT_SONNET_MODEL
    ANTHROPIC_DEFAULT_HAIKU_MODEL
    ANTHROPIC_CUSTOM_MODEL_OPTION
  )

  @name_environment_keys ~w(
    ANTHROPIC_DEFAULT_FABLE_MODEL_NAME
    ANTHROPIC_DEFAULT_OPUS_MODEL_NAME
    ANTHROPIC_DEFAULT_SONNET_MODEL_NAME
    ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME
    ANTHROPIC_CUSTOM_MODEL_OPTION_NAME
  )

  @type result :: %{
          available_models: [String.t()] | nil,
          configured_models: [%{id: String.t(), label: String.t() | nil, source: String.t()}],
          metadata: map()
        }

  @doc "Returns the effective locally observable model settings without exposing other keys."
  @spec model_configuration(keyword()) :: {:ok, result()} | {:error, term()}
  def model_configuration(opts \\ []) do
    settings_files =
      Keyword.get_lazy(opts, :settings_files, fn -> default_settings_files(opts) end)

    environment = Keyword.get_lazy(opts, :claude_environment, &System.get_env/0)

    with {:ok, settings} <- read_settings(settings_files),
         {:ok, available_models, allowlist_source} <- effective_allowlist(settings) do
      environment_models =
        settings
        |> configured_environment(environment)
        |> configured_models()

      configured_models =
        merge_model_overrides(environment_models, Enum.flat_map(settings, & &1.model_overrides))

      {:ok,
       %{
         available_models: available_models,
         configured_models: configured_models,
         metadata: %{
           allowlist_source: allowlist_source,
           settings_scopes: Enum.map(settings, & &1.scope),
           configured_model_count: length(configured_models)
         }
       }}
    end
  end

  defp default_settings_files(opts) do
    home = Keyword.get(opts, :claude_home, System.user_home!())
    directory = Keyword.get(opts, :directory, File.cwd!())

    managed =
      Keyword.get(opts, :managed_settings_files, [
        "/Library/Application Support/ClaudeCode/managed-settings.json",
        "/etc/claude-code/managed-settings.json"
      ])

    [
      %{scope: :user, path: Path.join([home, ".claude", "settings.json"])},
      %{scope: :project, path: Path.join([directory, ".claude", "settings.json"])},
      %{scope: :local, path: Path.join([directory, ".claude", "settings.local.json"])}
    ] ++ Enum.map(managed, &%{scope: :managed, path: &1})
  end

  defp read_settings(settings_files) when is_list(settings_files) do
    Enum.reduce_while(settings_files, {:ok, []}, fn entry, {:ok, acc} ->
      case read_setting(entry) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, setting} -> {:cont, {:ok, acc ++ [setting]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp read_settings(other), do: {:error, {:invalid_settings_files, other}}

  defp read_setting(%{scope: scope, contents: contents}) when is_binary(contents) do
    decode_setting(scope, :injected, contents)
  end

  defp read_setting(%{scope: scope, path: path}) when is_binary(path) do
    case File.read(path) do
      {:ok, contents} -> decode_setting(scope, path, contents)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, {:claude_settings_unreadable, scope, reason}}
    end
  end

  defp read_setting(other), do: {:error, {:invalid_settings_file, other}}

  defp decode_setting(scope, origin, contents) do
    case Jason.decode(contents) do
      {:ok, document} when is_map(document) ->
        with {:ok, available_models} <- optional_string_list(document, "availableModels"),
             {:ok, environment} <- safe_environment(document),
             {:ok, model_overrides} <- model_overrides(document) do
          {:ok,
           %{
             scope: scope,
             origin: origin,
             available_models: available_models,
             environment: environment,
             model_overrides: model_overrides
           }}
        end

      {:ok, _other} ->
        {:error, {:claude_settings_malformed, scope, :not_an_object}}

      {:error, _reason} ->
        {:error, {:claude_settings_malformed, scope, :invalid_json}}
    end
  end

  defp optional_string_list(document, key) do
    case Map.fetch(document, key) do
      :error ->
        {:ok, nil}

      {:ok, values} when is_list(values) ->
        if Enum.all?(values, &(is_binary(&1) and String.trim(&1) != "")),
          do: {:ok, Enum.uniq(values)},
          else: {:error, {:claude_settings_malformed, key, :invalid_string_list}}

      {:ok, _other} ->
        {:error, {:claude_settings_malformed, key, :invalid_string_list}}
    end
  end

  defp safe_environment(document) do
    case Map.get(document, "env", %{}) do
      environment when is_map(environment) ->
        {:ok, Map.take(environment, @model_environment_keys ++ @name_environment_keys)}

      _other ->
        {:error, {:claude_settings_malformed, "env", :not_an_object}}
    end
  end

  defp model_overrides(document) do
    case Map.get(document, "modelOverrides", %{}) do
      overrides when is_map(overrides) ->
        if Enum.all?(overrides, fn {key, value} ->
             is_binary(key) and String.trim(key) != "" and is_binary(value) and
               String.trim(value) != ""
           end) do
          {:ok,
           Enum.map(overrides, fn {id, provider_value} ->
             %{
               id: id,
               label: nil,
               source: "modelOverrides",
               provider_target_identity: model_override_identity(provider_value)
             }
           end)}
        else
          {:error, {:claude_settings_malformed, "modelOverrides", :invalid_string_map}}
        end

      _other ->
        {:error, {:claude_settings_malformed, "modelOverrides", :not_an_object}}
    end
  end

  defp model_override_identity(provider_value) do
    value =
      :crypto.hash(
        :sha256,
        ["stateagent:claude-model-override:v1\0", provider_value]
      )
      |> Base.encode16(case: :lower)

    %{algorithm: "sha256", revision: 1, value: value}
  end

  defp merge_model_overrides(environment_models, overrides) do
    effective_overrides =
      overrides
      |> Enum.reverse()
      |> Enum.uniq_by(& &1.id)
      |> Enum.reverse()

    override_by_id = Map.new(effective_overrides, &{&1.id, &1})

    configured =
      Enum.map(environment_models, fn model ->
        case Map.get(override_by_id, model.id) do
          nil -> model
          override -> Map.put(model, :provider_target_identity, override.provider_target_identity)
        end
      end)

    configured_ids = MapSet.new(environment_models, & &1.id)
    configured ++ Enum.reject(effective_overrides, &MapSet.member?(configured_ids, &1.id))
  end

  defp effective_allowlist(settings) do
    managed =
      settings
      |> Enum.filter(&(&1.scope == :managed and not is_nil(&1.available_models)))
      |> List.last()

    if managed do
      {:ok, managed.available_models, :managed}
    else
      lists =
        settings
        |> Enum.reject(&(&1.scope == :managed))
        |> Enum.map(& &1.available_models)
        |> Enum.reject(&is_nil/1)

      case lists do
        [] -> {:ok, nil, :none}
        lists -> {:ok, lists |> List.flatten() |> Enum.uniq(), :merged_local}
      end
    end
  end

  defp configured_environment(settings, environment) do
    settings_environment =
      Enum.reduce(settings, %{}, fn setting, acc -> Map.merge(acc, setting.environment) end)

    Map.merge(settings_environment, normalize_environment(environment))
  end

  defp normalize_environment(environment) when is_map(environment),
    do: Map.take(environment, @model_environment_keys ++ @name_environment_keys)

  defp normalize_environment(environment) when is_list(environment) do
    environment
    |> Enum.into(%{}, fn {key, value} -> {to_string(key), value} end)
    |> normalize_environment()
  end

  defp normalize_environment(_other), do: %{}

  defp configured_models(environment) do
    @model_environment_keys
    |> Enum.flat_map(fn key ->
      case Map.get(environment, key) do
        value when is_binary(value) ->
          id = String.trim(value)

          if id == "" do
            []
          else
            name_key = key <> "_NAME"
            label = present_label(Map.get(environment, name_key))
            [%{id: id, label: label, source: key}]
          end

        _other ->
          []
      end
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp present_label(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      label -> label
    end
  end

  defp present_label(_value), do: nil
end
