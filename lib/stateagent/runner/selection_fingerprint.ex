defmodule Stateagent.Runner.SelectionFingerprint do
  @moduledoc """
  Builds a non-secret, deterministic identity for resolved runner selections.

  Public ids are not enough to pin adapter behavior: a provider can remap the
  same id, change a permission mode's consequences, or replace the catalog
  behind an unchanged source label. The fingerprint hashes those semantics so
  preview, launch, and restoration can fail closed without persisting opaque
  provider values or raw discovery payloads.

  `observed_at` is deliberately excluded. It is freshness metadata rather than
  semantic identity, and including wall-clock probe time would make two
  equivalent fresh discoveries disagree. The source observation is instead
  identified by a hash of its opaque raw value and metadata.

  A failed discovery is the exception. Its raw value is error output, which can
  carry timestamps or request ids and says nothing about what will run. The
  fallback model, the permission mode and any configuration are still hashed.
  """

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Selection

  @revision 1
  @algorithm "sha256"

  @type public_fingerprint :: %{
          required(String.t()) => pos_integer() | String.t()
        }

  @doc "Returns the versioned public fingerprint for one effective policy."
  @spec build(Capabilities.t(), Selection.t() | nil, Selection.t() | nil) ::
          public_fingerprint()
  def build(%Capabilities{} = capabilities, model, permission_mode) do
    semantics = %{
      revision: @revision,
      runner_id: capabilities.runner_id,
      provider_id: capabilities.provider_id,
      capability_source: %{
        kind: capabilities.source.kind,
        version: capabilities.source.version,
        observation_identity: digest_term(observation(capabilities.source))
      },
      catalog_metadata: digest_term(capabilities.metadata),
      model: selection_semantics(model),
      permission_mode: selection_semantics(permission_mode)
    }

    %{
      "algorithm" => @algorithm,
      "revision" => @revision,
      "value" => digest_term(semantics)
    }
  end

  @doc "Validates the shape of a persisted public fingerprint."
  @spec valid?(term()) :: boolean()
  def valid?(
        %{
          "algorithm" => @algorithm,
          "revision" => @revision,
          "value" => value
        } = fingerprint
      )
      when map_size(fingerprint) == 3 and is_binary(value) and byte_size(value) == 64,
      do: String.match?(value, ~r/\A[0-9a-f]{64}\z/)

  def valid?(_fingerprint), do: false

  defp observation(%{raw: raw, metadata: %{discovery_error: _} = metadata}) do
    configuration = if is_map(raw), do: Map.get(raw, :configuration)
    %{configuration: configuration, metadata: Map.delete(metadata, :discovery_error)}
  end

  defp observation(source), do: %{raw: source.raw, metadata: source.metadata}

  defp selection_semantics(nil), do: nil

  defp selection_semantics(%Selection{
         effective: %Model{} = model,
         source: source
       }) do
    %{
      kind: :model,
      id: model.id,
      source: source,
      availability: model.availability,
      provider_value_identity: digest_term(model.provider_value),
      metadata_identity: digest_term(model.metadata)
    }
  end

  defp selection_semantics(%Selection{
         effective: %PermissionMode{} = mode,
         source: source
       }) do
    %{
      kind: :permission_mode,
      id: mode.id,
      source: source,
      availability: mode.availability,
      provider_value_identity: digest_term(mode.provider_value),
      filesystem: mode.filesystem,
      commands: mode.commands,
      network: mode.network,
      confirmation: mode.confirmation,
      metadata_identity: digest_term(mode.metadata)
    }
  end

  defp digest_term(term) do
    term
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
