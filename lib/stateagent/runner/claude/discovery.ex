defmodule Stateagent.Runner.Claude.Discovery do
  @moduledoc """
  Capability discovery for the installed Claude Code CLI.

  Claude Code has no stable non-interactive model-list command. Moving aliases
  come from the installed CLI's help, while exact version IDs come from a
  versioned catalog of models documented for Claude Code. Local
  `availableModels` and documented custom-model environment values are applied
  without retaining unrelated settings or secrets. Permission modes are parsed
  from the CLI's own enumerated `--permission-mode` choices.
  """

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.CapabilityDiscovery
  alias Stateagent.Runner.CapabilityDiscovery.Process
  alias Stateagent.Runner.Claude.Settings

  @runner_id "claude"
  @provider_id "anthropic"
  @catalog_version "claude-code-models-2026-08-27-v1"
  @documentation_url "https://code.claude.com/docs/en/model-config"
  @model_ids_documentation_url "https://platform.claude.com/docs/en/about-claude/models/model-ids-and-versions"
  @fallback_model_aliases [
    {"fable", "Claude Fable"},
    {"sonnet", "Claude Sonnet"},
    {"opus", "Claude Opus"}
  ]
  @documented_families ~w(fable sonnet opus haiku)
  @versioned_models [
    %{
      id: "claude-fable-5",
      label: "Claude Fable 5",
      family: "fable",
      version: "5",
      min: "2.1.170"
    },
    %{id: "claude-opus-5", label: "Claude Opus 5", family: "opus", version: "5", min: "2.1.219"},
    %{
      id: "claude-sonnet-5",
      label: "Claude Sonnet 5",
      family: "sonnet",
      version: "5",
      min: "2.1.197"
    },
    %{
      id: "claude-opus-4-8",
      label: "Claude Opus 4.8",
      family: "opus",
      version: "4.8",
      min: "2.1.154"
    },
    %{
      id: "claude-opus-4-7",
      label: "Claude Opus 4.7",
      family: "opus",
      version: "4.7",
      min: "2.1.111"
    },
    %{id: "claude-opus-4-6", label: "Claude Opus 4.6", family: "opus", version: "4.6", min: nil},
    %{
      id: "claude-sonnet-4-6",
      label: "Claude Sonnet 4.6",
      family: "sonnet",
      version: "4.6",
      min: nil
    },
    %{
      id: "claude-haiku-4-5-20251001",
      label: "Claude Haiku 4.5",
      family: "haiku",
      version: "4.5 (2025-10-01)",
      min: nil
    }
  ]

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
    process = Keyword.get(opts, :process_runner, Process)
    executable = Keyword.get(opts, :claude_executable, "claude")

    process_opts =
      Keyword.take(opts, [
        :env,
        :probe_timeout,
        :max_line_bytes,
        :max_output_bytes,
        :cleanup_grace,
        :cancel_id,
        :on_spawn,
        :on_cleanup
      ])

    with {:ok, %{status: 0, stdout: version_raw}} <-
           process.run(executable, ["--version"], process_opts),
         {:ok, installed_version} <- parse_cli_version(version_raw),
         {:ok, %{status: 0, stdout: help_raw}} <-
           process.run(executable, ["--help"], process_opts),
         {:ok, model_aliases} <- tag_version(parse_model_aliases(help_raw), installed_version),
         {:ok, permission_values} <-
           tag_version(parse_permission_modes(help_raw), installed_version),
         {:ok, configuration} <-
           tag_version(Settings.model_configuration(opts), installed_version) do
      version = String.trim(version_raw)

      source =
        source!(
          :discovered,
          version,
          observed_at,
          %{
            version: version_raw,
            help: help_raw,
            configuration: safe_configuration_raw(configuration)
          },
          %{
            model_catalog: :installed_aliases_plus_documented_versions,
            catalog_version: @catalog_version,
            documentation: documentation_sources(),
            account_availability: :unverified,
            configuration: configuration.metadata
          }
        )

      catalog =
        model_aliases
        |> alias_models()
        |> Kernel.++(versioned_models(installed_version))
        |> merge_configured_models(configuration.configured_models)
        |> apply_allowlist(configuration.available_models)

      Capabilities.new(
        runner_id: @runner_id,
        provider_id: @provider_id,
        availability: :available,
        source: source,
        models: catalog,
        permission_modes: Enum.map(permission_values, &permission_mode!/1),
        metadata: %{
          catalog_version: @catalog_version,
          account_availability: :unverified,
          available_models_source: configuration.metadata.allowlist_source
        }
      )
    else
      {:ok, %{status: status, stdout: raw}} -> {:error, {:cli_exit, status, raw}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fallback({:executable_not_found, _} = reason, observed_at, _opts) do
    source = source!(:unknown, nil, observed_at, nil, %{discovery_error: reason})

    {:ok,
     Capabilities.unavailable(@runner_id,
       provider_id: @provider_id,
       source: source,
       reason: reason
     )}
  end

  defp fallback({:claude_settings_error, reason}, observed_at, _opts) do
    unknown_settings(reason, observed_at)
  end

  defp fallback(reason, observed_at, opts) do
    case Settings.model_configuration(opts) do
      {:ok, configuration} -> curated_fallback(reason, observed_at, configuration)
      {:error, settings_reason} -> unknown_settings(settings_reason, observed_at)
    end
  end

  defp unknown_settings(reason, observed_at) do
    source =
      source!(:unknown, @catalog_version, observed_at, nil, %{
        discovery_error: reason,
        recovery: :repair_claude_settings
      })

    {:ok,
     Capabilities.unknown(@runner_id,
       provider_id: @provider_id,
       source: source,
       reason: {:invalid_claude_settings, reason},
       metadata: %{catalog_version: @catalog_version}
     )}
  end

  defp curated_fallback(reason, observed_at, configuration) do
    {installed_version, discovery_reason} = fallback_version_and_reason(reason)

    source =
      source!(
        :curated,
        @catalog_version,
        observed_at,
        %{
          discovery: failure_raw(discovery_reason),
          configuration: safe_configuration_raw(configuration)
        },
        %{
          discovery_error: discovery_reason,
          installed_cli_version: installed_version,
          fallback: :documented_cli_values,
          documentation: documentation_sources(),
          account_availability: :unverified,
          configuration: configuration.metadata
        }
      )

    catalog =
      @fallback_model_aliases
      |> alias_models()
      |> Kernel.++(versioned_models(installed_version))
      |> merge_configured_models(configuration.configured_models)
      |> apply_allowlist(configuration.available_models)

    Capabilities.new(
      runner_id: @runner_id,
      provider_id: @provider_id,
      availability: :available,
      source: source,
      reason: {:using_curated_fallback, discovery_reason},
      models: catalog,
      permission_modes: fallback_permission_modes(),
      metadata: %{
        catalog_version: @catalog_version,
        account_availability: :unverified,
        available_models_source: configuration.metadata.allowlist_source
      }
    )
  end

  @doc false
  @spec parse_model_aliases(binary()) :: {:ok, [{binary(), binary()}]} | {:error, term()}
  def parse_model_aliases(help) when is_binary(help) do
    case Regex.run(~r/--model\s+<model>.*?\(e\.g\.\s*([^)]+)\)/s, help, capture: :all_but_first) do
      [examples] ->
        aliases =
          Regex.scan(~r/['"]([^'"]+)['"]/, examples, capture: :all_but_first)
          |> List.flatten()
          |> Enum.uniq()

        if aliases == [],
          do: {:error, {:malformed_model_aliases, examples}},
          else: {:ok, Enum.map(aliases, &{&1, model_label(&1)})}

      nil ->
        {:error, {:malformed_help, help}}
    end
  end

  @doc false
  @spec parse_permission_modes(binary()) :: {:ok, [binary()]} | {:error, term()}
  def parse_permission_modes(help) when is_binary(help) do
    case Regex.run(
           ~r/--permission-mode\s+<mode>.*?choices:\s*([^)]+)\)/s,
           help,
           capture: :all_but_first
         ) do
      [choices] ->
        values = Regex.scan(~r/"([A-Za-z]+)"/, choices, capture: :all_but_first) |> List.flatten()
        if values == [], do: {:error, {:malformed_permission_modes, choices}}, else: {:ok, values}

      nil ->
        {:error, {:malformed_help, help}}
    end
  end

  defp alias_models(aliases) do
    Enum.map(aliases, fn {id, label} ->
      {:ok, model} =
        Model.new(
          id: id,
          label: "#{label} — latest (#{id})",
          provider_value: id,
          metadata: %{
            alias: true,
            selection_kind: :moving_alias,
            stability: :moving,
            family: id,
            catalog_origin: :installed_cli_help,
            account_availability: :unverified
          }
        )

      model
    end)
  end

  defp versioned_models(nil), do: []

  defp versioned_models(installed_version) do
    @versioned_models
    |> Enum.filter(&supported_by_cli?(&1, installed_version))
    |> Enum.map(fn entry ->
      {:ok, model} =
        Model.new(
          id: entry.id,
          label: "#{entry.label} — pinned (#{entry.id})",
          provider_value: entry.id,
          metadata: %{
            alias: false,
            selection_kind: :pinned_version,
            stability: :pinned,
            family: entry.family,
            version: entry.version,
            context_variant: :standard,
            catalog_origin: :curated_documentation,
            catalog_version: @catalog_version,
            minimum_cli_version: entry.min,
            account_availability: :unverified
          }
        )

      model
    end)
  end

  defp configured_models(configured_models) do
    Enum.map(configured_models, fn configured ->
      label = configured.label || "Configured Claude model"

      {:ok, model} =
        Model.new(
          id: configured.id,
          label: "#{label} — configured (#{configured.id})",
          provider_value: configured.id,
          metadata:
            maybe_put_provider_target_identity(
              %{
                alias: false,
                selection_kind: :configured,
                stability: :provider_configured,
                catalog_origin: :local_configuration,
                configuration_source: configured.source,
                configured_label: configured.label,
                account_availability: :unverified
              },
              configured
            )
        )

      model
    end)
  end

  defp merge_configured_models(models, configured_entries) do
    configured = configured_models(configured_entries)
    configured_by_id = Map.new(configured, &{&1.id, &1})

    merged =
      Enum.map(models, fn model ->
        case Map.get(configured_by_id, model.id) do
          nil ->
            model

          configured_model ->
            %{
              model
              | label:
                  if(configured_model.metadata.configured_label,
                    do: configured_model.label,
                    else: model.label
                  ),
                metadata:
                  Map.merge(
                    model.metadata,
                    maybe_put_provider_target_identity(
                      %{
                        configured: true,
                        configuration_source: configured_model.metadata.configuration_source
                      },
                      configured_model.metadata
                    )
                  )
            }
        end
      end)

    existing_ids = MapSet.new(models, & &1.id)
    merged ++ Enum.reject(configured, &MapSet.member?(existing_ids, &1.id))
  end

  defp maybe_put_provider_target_identity(metadata, configured) do
    case Map.get(configured, :provider_target_identity) do
      nil -> metadata
      identity -> Map.put(metadata, :provider_target_identity, identity)
    end
  end

  defp apply_allowlist(models, nil), do: models

  defp apply_allowlist(models, allowlist) do
    Enum.filter(models, &allowed_model?(&1, allowlist))
  end

  defp allowed_model?(model, allowlist) do
    family = model.metadata[:family]
    exact? = model.id in allowlist

    family_specific? =
      is_binary(family) and Enum.any?(allowlist, &version_selector_for_family?(&1, family))

    exact? or
      (is_binary(family) and family in allowlist and not family_specific?) or
      Enum.any?(allowlist, &documented_version_prefix?(&1, model.id))
  end

  defp version_selector_for_family?(entry, family) do
    case parse_version_id(entry) do
      {:ok, %{family: ^family}} -> true
      _other -> false
    end
  end

  defp documented_version_prefix?(selector, model_id) do
    with {:ok, selected} <- parse_version_id(selector),
         {:ok, model} <- parse_version_id(model_id),
         true <- selected.family == model.family,
         true <- selected.major == model.major do
      is_nil(selected.minor) or selected.minor == model.minor
    else
      _other -> false
    end
  end

  # Only canonical Claude IDs participate in prefix matching. An exact
  # configured/custom value is still accepted by `exact?` above, but strings
  # such as `claude-sonnet-5-arbitrary` cannot borrow support from the
  # documented `claude-sonnet-5` prefix.
  defp parse_version_id(id) do
    case Regex.run(
           ~r/^claude-(fable|sonnet|opus|haiku)-(\d+)(?:-(\d+))?(?:-(\d{8}))?$/,
           id,
           capture: :all_but_first
         ) do
      [family, major] when family in @documented_families ->
        {:ok, %{family: family, major: major, minor: nil}}

      [family, major, minor] when family in @documented_families ->
        {:ok, %{family: family, major: major, minor: minor}}

      [family, major, minor, _date] when family in @documented_families and minor != "" ->
        {:ok, %{family: family, major: major, minor: minor}}

      _other ->
        :error
    end
  end

  defp supported_by_cli?(%{min: nil}, _installed_version), do: true

  defp supported_by_cli?(%{min: minimum}, installed_version) do
    Version.compare(installed_version, minimum) in [:eq, :gt]
  end

  defp parse_cli_version(raw) do
    case Regex.run(~r/\b(\d+\.\d+\.\d+)\b/, raw, capture: :all_but_first) do
      [version] -> Version.parse(version)
      nil -> {:error, {:malformed_cli_version, raw}}
    end
  end

  defp tag_version({:ok, value}, _installed_version), do: {:ok, value}

  defp tag_version({:error, {:claude_settings_malformed, _, _} = reason}, _installed_version),
    do: {:error, {:claude_settings_error, reason}}

  defp tag_version({:error, {:claude_settings_unreadable, _, _} = reason}, _installed_version),
    do: {:error, {:claude_settings_error, reason}}

  defp tag_version({:error, reason}, installed_version),
    do: {:error, {:discovery_with_cli_version, installed_version, reason}}

  defp fallback_version_and_reason({:discovery_with_cli_version, version, reason}),
    do: {version, reason}

  defp fallback_version_and_reason(reason), do: {nil, reason}

  defp safe_configuration_raw(configuration) do
    %{
      available_models: configuration.available_models,
      configured_model_ids: Enum.map(configuration.configured_models, & &1.id)
    }
  end

  defp documentation_sources do
    %{
      claude_code: @documentation_url,
      model_ids: @model_ids_documentation_url
    }
  end

  defp model_label(id),
    do: "Claude " <> (id |> String.replace(~r/[-_]+/, " ") |> String.capitalize())

  defp fallback_permission_modes do
    ~w(manual acceptEdits plan dontAsk bypassPermissions)
    |> Enum.map(&permission_mode!/1)
  end

  defp permission_mode!("manual") do
    mode!(
      "manual",
      "Manual approval",
      "Claude asks before guarded actions.",
      "manual",
      :provider_managed,
      :prompt,
      :provider_managed,
      :required
    )
  end

  defp permission_mode!("acceptEdits") do
    mode!(
      "accept-edits",
      "Accept edits",
      "Claude may apply file edits while retaining provider-managed checks for other actions.",
      "acceptEdits",
      :workspace_write,
      :prompt,
      :provider_managed,
      :required
    )
  end

  defp permission_mode!("plan") do
    mode!(
      "plan",
      "Plan only",
      "Claude plans without making workspace changes.",
      "plan",
      :read_only,
      :denied,
      :provider_managed,
      :none
    )
  end

  defp permission_mode!("dontAsk") do
    mode!(
      "dont-ask",
      "Do not ask",
      "Claude does not prompt and denies actions that require approval.",
      "dontAsk",
      :provider_managed,
      :denied,
      :provider_managed,
      :none
    )
  end

  defp permission_mode!("bypassPermissions") do
    mode!(
      "bypass-permissions",
      "Bypass permissions",
      "Claude bypasses its permission prompts; use only inside an external sandbox.",
      "bypassPermissions",
      :unrestricted,
      :allowed,
      :allowed,
      :none
    )
  end

  defp permission_mode!("auto") do
    mode!(
      "auto",
      "Automatic",
      "Claude applies its installed automatic permission policy.",
      "auto",
      :provider_managed,
      :provider_managed,
      :provider_managed,
      :none
    )
  end

  defp permission_mode!(value) do
    mode!(
      value,
      "Unrecognized mode: #{value}",
      "This installed Claude version advertises a permission mode whose access semantics Stateagent has not modeled yet.",
      value,
      :unknown,
      :unknown,
      :unknown,
      :required,
      availability: :unknown,
      metadata: %{unrecognized_provider_mode: true}
    )
  end

  defp mode!(
         id,
         label,
         description,
         provider_value,
         filesystem,
         commands,
         network,
         confirmation,
         opts \\ []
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
        confirmation: confirmation,
        availability: Keyword.get(opts, :availability, :available),
        metadata: Keyword.get(opts, :metadata, %{})
      )

    mode
  end

  defp source!(kind, version, observed_at, raw, metadata) do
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

  defp failure_raw({:cli_exit, _status, raw}), do: raw
  defp failure_raw({:malformed_help, raw}), do: raw
  defp failure_raw({:malformed_model_aliases, raw}), do: raw
  defp failure_raw({:malformed_permission_modes, raw}), do: raw
  defp failure_raw({:malformed_cli_version, raw}), do: raw
  defp failure_raw(_reason), do: nil
end
