defmodule Stateagent.Browser.Protocol do
  @moduledoc """
  Provider-neutral browser-host protocol v1 validation and normalization.

  The transport is intentionally outside this module. Callers validate decoded JSON
  maps here before changing broker or executor state.
  """

  alias Stateagent.Browser.{Capabilities, Operations, ProtocolHash, Sensitive, WireEvidence}

  @protocol_version 1
  @max_wire_bytes 262_144
  @max_depth 16
  @max_id_bytes 128
  @max_safe_integer 9_007_199_254_740_991
  @max_body_entries 256
  @kinds ~w(hello welcome request response cancel host_event protocol_error ping pong)
  @operations ~w(browser_status browser_attach browser_detach browser_navigate browser_snapshot browser_screenshot)
  @error_codes ~w(unavailable disconnected restricted stale timed_out not_attached permission_required permission_revoked tab_closed target_replaced frame_inaccessible malformed_message unsupported_protocol unsupported_operation duplicate_conflict outcome_unknown artifact_too_large internal_executor_error invalid_deadline proposal_expired missing_grant malformed_params)

  def protocol_version, do: @protocol_version
  def kinds, do: @kinds
  def operations, do: @operations
  def error_codes, do: @error_codes

  @doc "Validates and normalizes a decoded JSON envelope. Unknown optional fields are retained."
  def validate(envelope) when is_map(envelope) do
    with :ok <- validate_encoded_size(envelope),
         :ok <- validate_shape(envelope, 0),
         :ok <- reject_auth_material(envelope),
         :ok <- required_integer(envelope, "protocol_version", @protocol_version),
         {:ok, kind} <- member(envelope, "kind", @kinds, :unsupported_kind),
         :ok <- opaque_id(envelope["message_id"], "message_id"),
         :ok <- sent_at(envelope["sent_at"]),
         :ok <- generation_fields(envelope, kind),
         {:ok, body} <- body(envelope),
         :ok <- validate_body(kind, body) do
      {:ok, normalize(envelope)}
    end
  end

  def validate(_), do: error(:malformed_message, "envelope must be an object")

  @doc "Returns a deterministic SHA-256 hash for duplicate request detection."
  def request_hash(%{"kind" => "request", "body" => body}) when is_map(body) do
    canonical_hash(body)
  end

  def request_hash(_), do: {:error, :not_a_request}

  @doc "Hashes a JSON value using recursively key-sorted compact JSON and SHA-256."
  def canonical_hash(value), do: ProtocolHash.hash(value)

  @doc "Duplicate identity is scoped to one connection generation and opaque request ID."
  def duplicate_key(generation, request_id) do
    with :ok <- opaque_id(generation, "connection_generation"),
         :ok <- opaque_id(request_id, "request_id"),
         do: {:ok, {generation, request_id}}
  end

  @doc "Classifies a repeated request ID by its stored and incoming canonical hashes."
  def duplicate_outcome(nil, _incoming_hash), do: :new
  def duplicate_outcome(hash, hash), do: :replay
  def duplicate_outcome(_stored_hash, _incoming_hash), do: {:error, "duplicate_conflict"}

  @doc "Checks that a response/event belongs to the broker's current connection generation."
  def generation_status(current, incoming) do
    with :ok <- opaque_id(current, "current_generation"),
         :ok <- opaque_id(incoming, "connection_generation") do
      if Plug.Crypto.secure_compare(current, incoming), do: :current, else: {:error, "stale"}
    end
  end

  @doc """
  Classifies per-generation incoming sequence state before broker mutation.

  Protocol v1 accepts only the immediate next sequence. The prior sequence with
  the same message ID is an idempotent replay; a different ID conflicts, older
  values are stale, and gaps are rejected.
  """
  def sequence_status(last_sequence, last_message_id, incoming_sequence, incoming_message_id)
      when is_integer(last_sequence) and last_sequence >= 0 and last_sequence <= @max_safe_integer and
             is_integer(incoming_sequence) and incoming_sequence > 0 and
             incoming_sequence <= @max_safe_integer do
    with :ok <- opaque_id(incoming_message_id, "incoming_message_id"),
         :ok <- prior_message_id(last_sequence, last_message_id) do
      classify_sequence(last_sequence, last_message_id, incoming_sequence, incoming_message_id)
    end
  end

  def sequence_status(_, _, _, _), do: error(:malformed_message, "invalid sequence state")

  defp classify_sequence(last_sequence, last_message_id, incoming_sequence, incoming_message_id) do
    cond do
      incoming_sequence == last_sequence + 1 -> :next
      incoming_sequence == last_sequence and incoming_message_id == last_message_id -> :replay
      incoming_sequence == last_sequence -> {:error, "duplicate_conflict"}
      incoming_sequence < last_sequence -> {:error, "stale"}
      true -> {:error, "malformed_message"}
    end
  end

  defp prior_message_id(0, nil), do: :ok
  defp prior_message_id(_sequence, message_id), do: opaque_id(message_id, "last_message_id")

  @doc "Returns whether a Unix epoch millisecond deadline has expired."
  def deadline_status(deadline_ms, now_ms \\ System.system_time(:millisecond))

  def deadline_status(deadline_ms, now_ms)
      when is_integer(deadline_ms) and is_integer(now_ms) do
    if deadline_ms <= now_ms, do: {:error, "timed_out"}, else: :active
  end

  def deadline_status(_, _), do: error(:malformed_message, "deadline_ms must be an integer")

  def structured_error(code, message, details \\ %{})

  def structured_error(code, message, details)
      when code in @error_codes and is_binary(message) and is_map(details) do
    %{
      "code" => code,
      "message" => safe_error_message(code),
      "details" => WireEvidence.sanitize(details).value
    }
  end

  def structured_error(_, _, _), do: raise(ArgumentError, "invalid browser-host error")

  defp validate_body("hello", body), do: Capabilities.validate_hello(body)
  defp validate_body("welcome", body), do: Capabilities.validate_welcome(body)

  defp validate_body("request", %{"params" => params} = body) do
    with {:ok, _operation} <- member(body, "operation", @operations, :unsupported_operation),
         :ok <- opaque_id(body["request_id"], "request_id"),
         :ok <- positive_integer(body["deadline_ms"], "deadline_ms"),
         :ok <-
           Operations.validate_request(
             body["operation"],
             params,
             body["deadline_ms"],
             body["request_id"]
           ) do
      :ok
    end
  end

  defp validate_body("request", _), do: error(:malformed_message, "request params are required")

  defp validate_body("response", body) do
    with :ok <- opaque_id(body["request_id"], "request_id"),
         {:ok, _operation} <- member(body, "operation", @operations, :unsupported_operation),
         :ok <- exactly_one?(body, "result", "error"),
         :ok <- validate_response_value(body) do
      :ok
    end
  end

  defp validate_body("cancel", body), do: opaque_id(body["request_id"], "request_id")
  defp validate_body("protocol_error", body), do: validate_error(body["error"])

  defp validate_body(kind, body) when kind in ~w(host_event ping pong),
    do: optional_map(body, "data")

  defp validate_response_value(%{"error" => error}), do: validate_error(error)

  defp validate_response_value(%{"operation" => operation, "result" => result})
       when is_map(result),
       do: Operations.validate_result(operation, result)

  defp validate_response_value(_),
    do: error(:malformed_message, "response result must be an object")

  defp validate_error(%{"code" => code, "message" => message} = error) do
    with true <- code in @error_codes || error(:unsupported_error, "unsupported error code"),
         true <-
           (is_binary(message) and byte_size(message) <= 1_024) ||
             error(:malformed_message, "invalid error message"),
         :ok <- optional_map(error, "details") do
      :ok
    end
  end

  defp validate_error(_), do: error(:malformed_message, "error must contain code and message")

  defp generation_fields(envelope, "hello") do
    if Map.has_key?(envelope, "connection_generation") or Map.has_key?(envelope, "sequence") do
      error(:malformed_message, "hello cannot carry generation fields")
    else
      :ok
    end
  end

  defp generation_fields(envelope, _kind) do
    with :ok <- opaque_id(envelope["connection_generation"], "connection_generation"),
         :ok <- positive_integer(envelope["sequence"], "sequence") do
      :ok
    end
  end

  defp body(%{"body" => body}) when is_map(body) and map_size(body) <= @max_body_entries,
    do: {:ok, body}

  defp body(_), do: error(:malformed_message, "body must be a bounded object")

  # Kind and operation already matched a closed lowercase vocabulary. Only these
  # two kinds carry a validated error; the same field elsewhere is unknown data.
  defp normalize(%{"kind" => kind, "body" => %{"error" => error}} = envelope)
       when kind in ~w(response protocol_error) do
    safe_error =
      error
      |> Map.put("message", safe_error_message(error["code"]))
      |> Map.update("details", %{}, &WireEvidence.sanitize(&1).value)

    put_in(envelope, ["body", "error"], safe_error)
  end

  defp normalize(envelope), do: envelope

  defp validate_encoded_size(value) do
    case Jason.encode(value) do
      {:ok, encoded} when byte_size(encoded) <= @max_wire_bytes -> :ok
      {:ok, _} -> error(:message_too_large, "envelope exceeds #{@max_wire_bytes} bytes")
      _ -> error(:malformed_message, "envelope is not JSON-compatible")
    end
  end

  defp validate_shape(_value, depth) when depth > @max_depth,
    do: error(:message_too_deep, "envelope exceeds #{@max_depth} levels")

  defp validate_shape(map, depth) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {key, value}, :ok ->
      if is_binary(key) do
        case validate_shape(value, depth + 1) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      else
        {:halt, error(:malformed_message, "object keys must be strings")}
      end
    end)
  end

  defp validate_shape(list, depth) when is_list(list) and length(list) <= 1_024 do
    Enum.reduce_while(list, :ok, fn value, :ok ->
      case validate_shape(value, depth + 1) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_shape(list, _depth) when is_list(list),
    do: error(:message_too_large, "array is too large")

  defp validate_shape(value, _depth)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: :ok

  defp validate_shape(_, _), do: error(:malformed_message, "unsupported JSON value")

  defp reject_auth_material(map) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {key, value}, :ok ->
      if Sensitive.key?(key) do
        {:halt, error(:malformed_message, "authentication material is transport-only")}
      else
        case reject_auth_material(value) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end
    end)
  end

  defp reject_auth_material(list) when is_list(list) do
    Enum.reduce_while(list, :ok, fn value, :ok ->
      case reject_auth_material(value) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp reject_auth_material(_), do: :ok

  defp required_integer(map, key, expected) do
    if map[key] == expected,
      do: :ok,
      else: error(:unsupported_protocol, "#{key} must be #{expected}")
  end

  defp member(map, key, allowed, code) do
    case map[key] do
      value when is_binary(value) ->
        if value in allowed, do: {:ok, value}, else: error(code, "unsupported #{key}")

      _ ->
        error(:malformed_message, "#{key} must be a string")
    end
  end

  defp opaque_id(value, name)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= @max_id_bytes do
    if String.printable?(value) and not String.contains?(value, ["\n", "\r", "\t"]),
      do: :ok,
      else: error(:malformed_message, "#{name} is invalid")
  end

  defp opaque_id(_, name),
    do: error(:malformed_message, "#{name} must be a bounded opaque string")

  defp positive_integer(value, _name)
       when is_integer(value) and value > 0 and value <= @max_safe_integer,
       do: :ok

  defp positive_integer(_, name),
    do: error(:malformed_message, "#{name} must be a positive integer")

  defp sent_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _, _} -> :ok
      _ -> error(:malformed_message, "sent_at must be ISO 8601")
    end
  end

  defp sent_at(_), do: error(:malformed_message, "sent_at must be ISO 8601")

  defp optional_map(map, key),
    do:
      if(not Map.has_key?(map, key) or is_map(map[key]),
        do: :ok,
        else: error(:malformed_message, "#{key} must be an object")
      )

  defp exactly_one?(map, left, right),
    do:
      if(Map.has_key?(map, left) != Map.has_key?(map, right),
        do: :ok,
        else: error(:malformed_message, "response must contain exactly one of result or error")
      )

  defp error(code, message), do: {:error, %{code: code, message: message}}

  defp safe_error_message("unavailable"), do: "Browser host is unavailable"
  defp safe_error_message("disconnected"), do: "Browser host is disconnected"
  defp safe_error_message("restricted"), do: "Firefox restricts this target"
  defp safe_error_message("stale"), do: "Browser target state is stale"
  defp safe_error_message("timed_out"), do: "Browser request timed out"
  defp safe_error_message("not_attached"), do: "No browser target is attached"
  defp safe_error_message("permission_required"), do: "Browser permission is required"
  defp safe_error_message("permission_revoked"), do: "Browser permission was revoked"
  defp safe_error_message("tab_closed"), do: "Attached tab was closed"
  defp safe_error_message("target_replaced"), do: "Attached document was replaced"
  defp safe_error_message("frame_inaccessible"), do: "A frame is inaccessible"
  defp safe_error_message("malformed_message"), do: "Browser host message is malformed"
  defp safe_error_message("unsupported_protocol"), do: "Browser host protocol is unsupported"
  defp safe_error_message("unsupported_operation"), do: "Browser operation is unsupported"

  defp safe_error_message("duplicate_conflict"),
    do: "Duplicate request conflicts with prior input"

  defp safe_error_message("outcome_unknown"), do: "Browser request outcome is unknown"
  defp safe_error_message("artifact_too_large"), do: "Browser artifact exceeds its size limit"
  defp safe_error_message("internal_executor_error"), do: "Browser executor failed"

  defp safe_error_message("invalid_deadline"),
    do: "Browser request deadline is invalid or already expired"

  defp safe_error_message("proposal_expired"), do: "Attach proposal has expired"
  defp safe_error_message("missing_grant"), do: "Artifact upload grant is missing"
  defp safe_error_message("malformed_params"), do: "Browser request parameters are malformed"
end
