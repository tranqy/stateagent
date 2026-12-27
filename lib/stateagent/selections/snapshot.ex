defmodule Stateagent.Selections.Snapshot do
  @moduledoc """
  Durable codec for the session selection snapshot.

  This module owns the public wire shape shared by the event spine and runner
  resolution: folding the first durable `selection.resolved` (or legacy
  `session.started.selections`) event, serializing an effective policy, and
  decoding/validating a persisted snapshot. It deliberately depends on neither
  `Stateagent.Selections` (the emitter) nor `Stateagent.Runner.SelectionPolicy`
  (the resolver), so those two modules no longer reference each other.

  The persisted payload carries no opaque provider values: it records public
  ids, their provenance source, and a non-secret semantic fingerprint. Schema
  v1 predates the fingerprint and remains resumable with historical
  id/source-only validation.
  """

  alias Stateagent.Events.Event
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.Selection
  alias Stateagent.Runner.SelectionFingerprint

  @sources ~w(session_override runner_default harness_default provider_default)

  @doc "Returns the first durable selection snapshot found in an event log."
  @spec fold([Stateagent.Events.Event.t()]) :: :legacy | {:ok, map()}
  def fold(events) when is_list(events) do
    Enum.find_value(events, fn
      %Event{type: "selection.resolved", payload: %{"selections" => selections}} ->
        {:ok, selections}

      %{type: "selection.resolved", payload: %{"selections" => selections}} ->
        {:ok, selections}

      _event ->
        nil
    end) || legacy_fold(events)
  end

  defp legacy_fold(events) do
    Enum.find_value(events, :legacy, fn
      %{type: "session.started", payload: %{"selections" => selections}} -> {:ok, selections}
      _event -> nil
    end)
  end

  @doc "Loads and decodes the first versioned selection snapshot from an event log."
  @spec load_session([Stateagent.Events.Event.t()]) ::
          :legacy | {:ok, map()} | {:error, term()}
  def load_session(events) when is_list(events) do
    case fold(events) do
      :legacy -> :legacy
      {:ok, payload} -> decode_payload(payload)
    end
  end

  @doc "Serializes public ids, sources, and a non-secret semantic fingerprint."
  @spec to_event_payload(map()) :: map()
  def to_event_payload(policy) do
    %{
      "schema_version" => 2,
      "runner_id" => policy.runner_id,
      "semantic_fingerprint" => policy.semantic_fingerprint,
      "requested" => RequestedSelections.to_map(policy.requested),
      "effective" => %{
        "model" => encode_selection(policy.model),
        "permission_mode" => encode_selection(policy.permission_mode)
      }
    }
  end

  @doc "Whether the effective permission mode requires deliberate acknowledgement."
  @spec confirmation_required?(map()) :: boolean()
  def confirmation_required?(%{permission_mode: nil}), do: false

  def confirmation_required?(%{permission_mode: %Selection{effective: mode}}) do
    mode.confirmation == :required or mode.filesystem == :unrestricted or
      mode.commands == :allowed or mode.network == :allowed
  end

  @doc "Fails closed when a restored policy's semantics differ from the persisted fingerprint."
  @spec verify_restored_fingerprint(1 | 2, term(), map()) :: :ok | {:error, term()}
  def verify_restored_fingerprint(1, nil, _policy), do: :ok

  def verify_restored_fingerprint(2, fingerprint, policy) do
    with :ok <- validate_v2_fingerprint(fingerprint) do
      if fingerprint == policy.semantic_fingerprint,
        do: :ok,
        else: {:error, {:selection_semantics_changed, fingerprint, policy.semantic_fingerprint}}
    end
  end

  def verify_restored_fingerprint(1, _fingerprint, _policy),
    do: {:error, {:invalid_persisted_selections, :schema_v1_fingerprint}}

  def verify_restored_fingerprint(_schema_version, _fingerprint, _policy),
    do: {:error, {:invalid_persisted_selections, :schema_version}}

  @doc "Reduces a persisted payload to the public fields used in error reporting."
  @spec public_expected(term()) :: map()
  def public_expected(expected) when is_map(expected) do
    %{
      "schema_version" => Map.get(expected, "schema_version"),
      "runner_id" => Map.get(expected, "runner_id"),
      "semantic_fingerprint" => Map.get(expected, "semantic_fingerprint"),
      "requested" => public_requested(Map.get(expected, "requested")),
      "effective" => public_effective(Map.get(expected, "effective"))
    }
  end

  def public_expected(_expected), do: nil

  @doc "Validates a persisted public fingerprint's shape."
  @spec validate_v2_fingerprint(term()) :: :ok | {:error, term()}
  def validate_v2_fingerprint(fingerprint) do
    if SelectionFingerprint.valid?(fingerprint),
      do: :ok,
      else: invalid_v2_fingerprint(fingerprint_error(fingerprint))
  end

  defp decode_payload(%{"schema_version" => 2} = payload) do
    with {:ok, fingerprint} <- fetch_v2_fingerprint(payload),
         :ok <- validate_v2_fingerprint(fingerprint) do
      decode_v2_payload(payload, fingerprint)
    end
  end

  defp decode_payload(%{
         "schema_version" => 1,
         "runner_id" => runner_id,
         "requested" => requested,
         "effective" => effective
       })
       when is_binary(runner_id) and is_map(requested) and is_map(effective) do
    decode_versioned_payload(1, runner_id, requested, effective, nil)
  end

  defp decode_payload(payload), do: {:error, {:invalid_persisted_selections, payload}}

  defp decode_v2_payload(
         %{
           "runner_id" => runner_id,
           "requested" => requested,
           "effective" => effective
         },
         fingerprint
       )
       when is_binary(runner_id) and is_map(requested) and is_map(effective) do
    decode_versioned_payload(2, runner_id, requested, effective, fingerprint)
  end

  defp decode_v2_payload(_payload, _fingerprint),
    do: {:error, {:invalid_persisted_selections, :schema_v2_payload}}

  defp decode_versioned_payload(schema_version, runner_id, requested, effective, fingerprint) do
    with :ok <- validate_persisted_runner_id(runner_id),
         {:ok, requested} <- RequestedSelections.new(requested),
         {:ok, model} <- decode_choice(Map.get(effective, "model")),
         {:ok, permission_mode} <- decode_choice(Map.get(effective, "permission_mode")),
         :ok <- validate_requested(requested.model_id, model),
         :ok <- validate_requested(requested.permission_mode_id, permission_mode) do
      {:ok,
       %{
         schema_version: schema_version,
         runner_id: runner_id,
         requested: requested,
         model: model,
         permission_mode: permission_mode,
         semantic_fingerprint: fingerprint
       }}
    else
      {:error, _reason} = error -> error
    end
  end

  defp decode_choice(nil), do: {:ok, nil}

  defp decode_choice(%{"id" => id, "source" => source})
       when is_binary(id) and source in @sources do
    {:ok, Selection.choice(id, source_atom(source))}
  end

  defp decode_choice(value), do: {:error, {:invalid_persisted_selection, value}}

  defp validate_requested(nil, %{source: :session_override} = choice),
    do: {:error, {:invalid_persisted_request, nil, choice}}

  defp validate_requested(nil, _choice), do: :ok
  defp validate_requested(id, %{id: id, source: :session_override}), do: :ok

  defp validate_requested(id, choice),
    do: {:error, {:invalid_persisted_request, id, choice}}

  defp encode_selection(nil), do: nil

  defp encode_selection(%Selection{effective: effective, source: source}) do
    %{"id" => effective.id, "source" => Atom.to_string(source)}
  end

  defp validate_persisted_runner_id(runner_id) do
    if String.trim(runner_id) == "",
      do: {:error, {:invalid_persisted_selections, :runner_id}},
      else: :ok
  end

  defp fetch_v2_fingerprint(payload) do
    case Map.fetch(payload, "semantic_fingerprint") do
      {:ok, fingerprint} -> {:ok, fingerprint}
      :error -> invalid_v2_fingerprint(:missing)
    end
  end

  defp fingerprint_error(nil), do: :null

  defp fingerprint_error(%{
         "algorithm" => "sha256",
         "revision" => 1,
         "value" => value
       })
       when not is_binary(value),
       do: :invalid_value_type

  defp fingerprint_error(%{
         "algorithm" => "sha256",
         "revision" => 1,
         "value" => value
       })
       when byte_size(value) != 64,
       do: :invalid_value_length

  defp fingerprint_error(%{"algorithm" => "sha256", "revision" => 1}),
    do: :invalid_value_format

  defp fingerprint_error(%{"algorithm" => "sha256"}), do: :unsupported_revision
  defp fingerprint_error(%{}), do: :unsupported_algorithm
  defp fingerprint_error(_fingerprint), do: :invalid_type

  defp invalid_v2_fingerprint(reason) do
    {:error,
     {:invalid_persisted_selections,
      %{schema_version: 2, field: :semantic_fingerprint, reason: reason}}}
  end

  defp public_requested(requested) when is_map(requested),
    do: Map.take(requested, ["model_id", "permission_mode_id"])

  defp public_requested(_requested), do: nil

  defp public_effective(effective) when is_map(effective) do
    %{
      "model" => public_choice(Map.get(effective, "model")),
      "permission_mode" => public_choice(Map.get(effective, "permission_mode"))
    }
  end

  defp public_effective(_effective), do: nil

  defp public_choice(choice) when is_map(choice), do: Map.take(choice, ["id", "source"])
  defp public_choice(_choice), do: nil

  defp source_atom("session_override"), do: :session_override
  defp source_atom("runner_default"), do: :runner_default
  defp source_atom("harness_default"), do: :harness_default
  defp source_atom("provider_default"), do: :provider_default
end
