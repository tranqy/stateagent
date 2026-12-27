defmodule Stateagent.Selections do
  @moduledoc """
  Event-spine observability and pure restoration for session selections.

  Selection attempts are recorded before a session process exists. The events
  deliberately separate the requested public IDs, provider capability evidence,
  validation outcomes, the effective policy, and any user confirmation. Raw
  discovery evidence is retained after recursively redacting secret-bearing
  keys; opaque invocation values remain adapter-private and are represented by
  the policy's non-secret semantic fingerprint.

  `fold/1` is pure. It prefers the first durable `selection.resolved` event and
  falls back to the historical `session.started.selections` snapshot, so logs
  written before the selection event family remain resumable.
  """

  alias Stateagent.Events
  alias Stateagent.Redaction
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Selections.Snapshot

  @doc """
  Resolves a provider-neutral selection preview without emitting events.

  Read-only previews (the Observatory launch form) and the launch boundary
  share this one resolution path, so preview rules cannot drift from launch
  rules. Accepts a runner module or a durable catalog id.
  """
  @spec preview(module() | String.t(), keyword() | map() | RequestedSelections.t(), keyword()) ::
          {:ok, SelectionPolicy.t()} | {:error, term()}
  def preview(runner, requested, opts \\ [])

  def preview(runner, requested, opts) when is_atom(runner) do
    with {:ok, requested} <- normalize_requested(requested) do
      SelectionPolicy.resolve(runner, requested, opts)
    end
  end

  def preview(runner_id, requested, opts) when is_binary(runner_id) do
    case Catalog.fetch(runner_id) do
      {:ok, runner} -> preview(runner, requested, opts)
      :error -> {:error, :unknown_runner}
    end
  end

  defp normalize_requested(%RequestedSelections{} = requested), do: {:ok, requested}

  defp normalize_requested(params) when is_list(params),
    do: params |> Map.new() |> normalize_requested()

  defp normalize_requested(params) when is_map(params), do: RequestedSelections.new(params)

  @doc "Starts one causally linked selection attempt in the calling process."
  def start(session_id, requested, runner, mode) do
    correlation_id = Ecto.UUID.generate()

    {:ok, event} =
      Events.emit(
        session_id,
        "selection.requested",
        %{
          "schema_version" => 1,
          "mode" => to_string(mode),
          "runner" => inspect(runner),
          "requested" => RequestedSelections.to_map(requested)
        },
        provenance:
          Events.provenance(:harness, "selection", initiated_by: Events.actor(:user, "operator")),
        correlation_id: correlation_id
      )

    %{session_id: session_id, correlation_id: correlation_id, causation_id: event.event_id}
  end

  @doc "Returns a callback suitable for `SelectionPolicy.resolve/3` and `restore/3`."
  def observer(context) do
    fn stage, value ->
      payload = stage_payload(stage, value)
      type = if stage == :capabilities, do: "selection.capabilities", else: "selection.validated"
      emit(context, type, payload)
    end
  end

  @doc "Records the effective public policy and returns the emitted event."
  def resolved(context, policy) do
    emit(context, "selection.resolved", %{
      "schema_version" => 1,
      "status" => "resolved",
      "selections" => Snapshot.to_event_payload(policy),
      "provider_invocation" => %{
        "visibility" => "adapter_private",
        "redacted" => true,
        "semantic_fingerprint" => policy.semantic_fingerprint
      }
    })
  end

  @doc "Records a failed resolution without leaking opaque provider terms."
  def rejected(context, reason, phase \\ :validation) do
    emit(context, "selection.rejected", %{
      "schema_version" => 1,
      "status" => "rejected",
      "phase" => to_string(phase),
      "error" => error_payload(reason)
    })
  end

  @doc "Records whether deliberate permission confirmation was required and accepted."
  def confirmation(context, policy, given, result) do
    required = Snapshot.confirmation_required?(policy)

    status =
      case {required, result} do
        {false, :ok} -> "not_required"
        {false, _error} -> "rejected"
        {true, :ok} -> "accepted"
        {true, _error} when is_nil(given) -> "missing"
        {true, _error} -> "rejected"
      end

    emit(
      context,
      "selection.confirmation",
      %{
        "schema_version" => 1,
        "required" => required,
        "status" => status,
        "permission_mode_id" =>
          get_in(Snapshot.to_event_payload(policy), ["effective", "permission_mode", "id"])
      },
      actor: {:user, "operator"}
    )
  end

  @doc "Purely returns the first durable resolved selection snapshot."
  defdelegate fold(events), to: Snapshot

  defp emit(context, type, payload, opts \\ []) do
    {actor_type, actor_id} = Keyword.get(opts, :actor, {:harness, "selection"})

    Events.emit(context.session_id, type, payload,
      provenance: Events.provenance(actor_type, actor_id),
      causation_id: context.causation_id,
      correlation_id: context.correlation_id
    )
  end

  defp stage_payload(:capabilities, %Capabilities{} = capabilities) do
    %{
      "schema_version" => 1,
      "runner_id" => capabilities.runner_id,
      "provider_id" => capabilities.provider_id,
      "availability" => to_string(capabilities.availability),
      "source" => %{
        "kind" => to_string(capabilities.source.kind),
        "version" => capabilities.source.version,
        "observed_at" => encode_datetime(capabilities.source.observed_at),
        "raw_visibility" => "operator",
        "raw" => redact(capabilities.source.raw)
      },
      "models" => Enum.map(capabilities.models, &public_capability/1),
      "permission_modes" => Enum.map(capabilities.permission_modes, &public_capability/1)
    }
  end

  defp stage_payload({:validated, kind}, {:ok, selection}) do
    %{
      "schema_version" => 1,
      "kind" => to_string(kind),
      "status" => "accepted",
      "requested" => selection && selection.requested && stringify(selection.requested),
      "effective_id" => selection && selection.effective.id,
      "source" => selection && to_string(selection.source),
      "fallback" => selection && selection.fallback && stringify(selection.fallback)
    }
  end

  defp stage_payload({:validated, kind}, {:error, reason}) do
    %{
      "schema_version" => 1,
      "kind" => to_string(kind),
      "status" => "rejected",
      "error" => error_payload(reason)
    }
  end

  defp public_capability(item) do
    %{"id" => item.id, "label" => item.label, "availability" => to_string(item.availability)}
  end

  defp error_payload(%SelectionError{} = error) do
    %{
      "code" => to_string(error.code),
      "message" => error.message,
      "kind" => error.kind && to_string(error.kind),
      "runner_id" => error.runner_id,
      "requested" => error.requested,
      "availability" => error.availability && to_string(error.availability),
      "available" => error.available,
      "details" => redact(error.details)
    }
  end

  defp error_payload(reason),
    do: %{"code" => reason_code(reason), "message" => reason |> redact() |> inspect()}

  defp reason_code({code, _rest}) when is_atom(code), do: to_string(code)
  defp reason_code(code) when is_atom(code), do: to_string(code)
  defp reason_code(_reason), do: "selection_error"

  # Secret classification is delegated to the one unified redaction module;
  # this layer only JSON-encodes native terms so payloads round-trip the
  # spine, then redacts the encoded form (structs are expanded first, so
  # secret-bearing struct fields are still caught).
  defp redact(value), do: value |> encode() |> Redaction.redact()

  defp encode(nil), do: nil
  defp encode(%DateTime{} = value), do: DateTime.to_iso8601(value)

  defp encode(%module{} = value) do
    value
    |> Map.from_struct()
    |> Map.put(:__struct__, inspect(module))
    |> encode()
  end

  defp encode(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), encode(value)} end)
  end

  defp encode(list) when is_list(list), do: Enum.map(list, &encode/1)
  defp encode(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&encode/1)
  defp encode(value) when is_atom(value), do: to_string(value)
  defp encode(value) when is_binary(value) or is_number(value) or is_boolean(value), do: value
  defp encode(value), do: inspect(value)

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), to_string(value)} end)
  defp encode_datetime(nil), do: nil
  defp encode_datetime(value), do: DateTime.to_iso8601(value)
end
