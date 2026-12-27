defmodule Stateagent.Browser.Operations do
  @moduledoc """
  Closed request/result schemas for browser-host protocol v1 operations.

  Screenshot bytes use a Stateagent-authoritative, authenticated binary evidence
  ingestion endpoint described by the one-shot `artifact_upload` grant. `grant_ref`
  is an opaque server-side token reference, never an upload token or credential. It is not
  an unobserved activity channel: no bytes or credential enter the application/event
  envelope, and a normalized `Stateagent.Events` artifact event is emitted only
  after Stateagent validates and issues a receipt.
  """

  @max_snapshot_nodes 10_000
  @max_snapshot_depth 128
  @max_string 4_096
  @sha256 ~r/^[0-9a-f]{64}$/

  def validate_request("browser_status", params), do: exact_keys(params, [])

  def validate_request(
        "browser_attach",
        %{"user_gesture" => true, "attach_proposal_id" => proposal_id} = params
      ) do
    with :ok <- exact_keys(params, ~w(user_gesture attach_proposal_id)),
         :ok <- opaque(proposal_id, "attach_proposal_id"),
         do: :ok
  end

  def validate_request("browser_detach", params),
    do: with_attachment(params, ["attachment_id"])

  def validate_request("browser_navigate", %{"url" => url} = params) do
    with :ok <- with_document(params, ~w(attachment_id document_id url)),
         :ok <- http_url(url),
         do: :ok
  end

  def validate_request("browser_snapshot", params) do
    with :ok <- with_document(params, ~w(attachment_id document_id), ~w(max_nodes max_depth)),
         :ok <- optional_range(params, "max_nodes", 1, @max_snapshot_nodes),
         :ok <- optional_range(params, "max_depth", 1, @max_snapshot_depth),
         do: :ok
  end

  def validate_request("browser_screenshot", %{"artifact_upload" => upload} = params) do
    with :ok <- with_document(params, ~w(attachment_id document_id artifact_upload)),
         :ok <- artifact_upload(upload),
         do: :ok
  end

  def validate_request(_, _), do: error("invalid operation parameters")

  def validate_request("browser_screenshot" = operation, params, deadline_ms) do
    with :ok <- validate_request(operation, params),
         true <-
           params["artifact_upload"]["deadline_ms"] == deadline_ms ||
             error("artifact upload deadline does not match request"),
         do: :ok
  end

  def validate_request(operation, params, _deadline_ms), do: validate_request(operation, params)

  def validate_request("browser_screenshot" = operation, params, deadline_ms, request_id) do
    with :ok <- validate_request(operation, params, deadline_ms),
         true <-
           params["artifact_upload"]["request_id"] == request_id ||
             error("artifact upload request correlation mismatch"),
         do: :ok
  end

  def validate_request(operation, params, deadline_ms, _request_id),
    do: validate_request(operation, params, deadline_ms)

  def validate_result(
        "browser_status",
        %{"connection_status" => status, "attached" => attached} = result
      )
      when status in ~w(connected disconnected) and is_boolean(attached) do
    with :ok <- exact_keys(result, ~w(connection_status attached), ~w(attachment_id document_id)),
         :ok <- status_attachment(attached, result),
         do: :ok
  end

  def validate_result("browser_attach", result) do
    with :ok <-
           with_document(
             result,
             ~w(attachment_id document_id attach_proposal_id url title)
           ),
         :ok <- opaque(result["attach_proposal_id"], "attach_proposal_id"),
         :ok <- http_url(result["url"]),
         :ok <- bounded_string(result["title"], "title"),
         do: :ok
  end

  def validate_result("browser_detach", %{"detached" => true} = result),
    do: with_attachment(result, ~w(attachment_id detached))

  def validate_result("browser_navigate", result) do
    with :ok <- with_document(result, ~w(attachment_id document_id url)),
         :ok <- http_url(result["url"]),
         do: :ok
  end

  def validate_result("browser_snapshot", result) do
    with :ok <-
           with_document(
             result,
             ~w(attachment_id document_id fidelity truncated nodes inaccessible_frames)
           ),
         true <-
           result["fidelity"] == "dom_aria_derived" ||
             error("snapshot fidelity must be dom_aria_derived"),
         true <- is_boolean(result["truncated"]) || error("snapshot truncated must be boolean"),
         :ok <- snapshot_nodes(result["nodes"]),
         :ok <- inaccessible_frames(result["inaccessible_frames"]),
         do: :ok
  end

  def validate_result("browser_screenshot", result) do
    with :ok <- with_document(result, ~w(attachment_id document_id artifact_receipt)),
         :ok <- artifact_receipt(result["artifact_receipt"]),
         do: :ok
  end

  def validate_result(_, _), do: error("invalid operation result")

  @doc "Validates identities that span a request/result exchange."
  def validate_exchange(operation, params, result) do
    with :ok <- validate_request(operation, params),
         :ok <- validate_result(operation, result),
         :ok <- proposal_transition(operation, params, result),
         :ok <- same_attachment(operation, params, result),
         :ok <- document_transition(operation, params, result),
         :ok <- artifact_transition(operation, params, result),
         do: :ok
  end

  defp proposal_transition("browser_attach", params, result) do
    if params["attach_proposal_id"] == result["attach_proposal_id"],
      do: :ok,
      else: error("attach result does not match proposal")
  end

  defp proposal_transition(_, _, _), do: :ok

  defp same_attachment(operation, params, result)
       when operation in ~w(browser_detach browser_navigate browser_snapshot browser_screenshot) do
    if params["attachment_id"] == result["attachment_id"],
      do: :ok,
      else: error("result attachment does not match request")
  end

  defp same_attachment(_, _, _), do: :ok

  defp document_transition("browser_navigate", params, result) do
    if params["document_id"] != result["document_id"],
      do: :ok,
      else: error("navigation must replace the document identity")
  end

  defp document_transition(operation, params, result)
       when operation in ~w(browser_snapshot browser_screenshot) do
    if params["document_id"] == result["document_id"],
      do: :ok,
      else: error("result document does not match request")
  end

  defp document_transition(_, _, _), do: :ok

  defp artifact_transition("browser_screenshot", params, result) do
    upload = params["artifact_upload"]
    receipt = result["artifact_receipt"]

    cond do
      upload["upload_id"] != receipt["upload_id"] ->
        error("artifact receipt does not match upload grant")

      receipt["byte_size"] > upload["max_bytes"] ->
        error("artifact receipt exceeds upload grant")

      receipt["media_type"] not in upload["media_types"] ->
        error("artifact receipt media type was not granted")

      true ->
        :ok
    end
  end

  defp artifact_transition(_, _, _), do: :ok

  defp artifact_upload(upload) when is_map(upload) do
    with :ok <-
           exact_keys(
             upload,
             ~w(upload_id grant_ref request_id max_bytes media_types expires_at deadline_ms)
           ),
         :ok <- opaque(upload["upload_id"], "upload_id"),
         :ok <- opaque(upload["grant_ref"], "grant_ref"),
         :ok <- opaque(upload["request_id"], "request_id"),
         true <-
           (is_integer(upload["max_bytes"]) and upload["max_bytes"] in 1..10_000_000) ||
             error("invalid artifact upload max_bytes"),
         true <-
           upload["media_types"] in [["image/png"], ["image/jpeg"], ["image/png", "image/jpeg"]] ||
             error("invalid artifact upload media_types"),
         :ok <- iso8601(upload["expires_at"], "expires_at"),
         true <-
           (is_integer(upload["deadline_ms"]) and upload["deadline_ms"] > 0 and
              upload["deadline_ms"] <= 9_007_199_254_740_991) ||
             error("invalid artifact upload deadline"),
         :ok <- expiry_matches_deadline(upload["expires_at"], upload["deadline_ms"]),
         do: :ok
  end

  defp artifact_upload(_), do: error("artifact_upload must be an object")

  defp artifact_receipt(receipt) when is_map(receipt) do
    with :ok <-
           exact_keys(
             receipt,
             ~w(receipt_id artifact_ref upload_id media_type byte_size sha256 width height)
           ),
         :ok <- opaque(receipt["receipt_id"], "receipt_id"),
         :ok <- opaque(receipt["artifact_ref"], "artifact_ref"),
         :ok <- opaque(receipt["upload_id"], "upload_id"),
         true <-
           receipt["media_type"] in ~w(image/png image/jpeg) ||
             error("unsupported screenshot media_type"),
         true <-
           (is_integer(receipt["byte_size"]) and receipt["byte_size"] in 1..10_000_000) ||
             error("invalid screenshot byte_size"),
         true <-
           (is_binary(receipt["sha256"]) and Regex.match?(@sha256, receipt["sha256"])) ||
             error("invalid screenshot sha256"),
         true <-
           (is_integer(receipt["width"]) and receipt["width"] in 1..100_000) ||
             error("invalid screenshot width"),
         true <-
           (is_integer(receipt["height"]) and receipt["height"] in 1..100_000) ||
             error("invalid screenshot height"),
         do: :ok
  end

  defp artifact_receipt(_), do: error("artifact_receipt must be an object")

  defp iso8601(value, _name) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _, _} -> :ok
      _ -> error("timestamp must be ISO 8601")
    end
  end

  defp iso8601(_, name), do: error("#{name} must be ISO 8601")

  defp expiry_matches_deadline(expires_at, deadline_ms) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, datetime, _offset} ->
        if DateTime.to_unix(datetime, :millisecond) == deadline_ms,
          do: :ok,
          else: error("artifact upload expiry must match request deadline")

      _ ->
        error("artifact upload expiry is invalid")
    end
  end

  defp status_attachment(false, result) do
    if Map.has_key?(result, "attachment_id") or Map.has_key?(result, "document_id"),
      do: error("detached status cannot carry target identities"),
      else: :ok
  end

  defp status_attachment(true, result) do
    with :ok <- opaque(result["attachment_id"], "attachment_id"),
         :ok <- opaque(result["document_id"], "document_id"),
         do: :ok
  end

  defp with_attachment(map, allowed, optional \\ []) do
    with true <- is_map(map) || error("parameters must be an object"),
         :ok <- exact_keys(map, allowed, optional),
         :ok <- opaque(map["attachment_id"], "attachment_id"),
         do: :ok
  end

  defp with_document(map, allowed, optional \\ []) do
    with :ok <- with_attachment(map, allowed, optional),
         :ok <- opaque(map["document_id"], "document_id"),
         do: :ok
  end

  defp exact_keys(map, required, optional \\ [])

  defp exact_keys(map, required, optional) when is_map(map) do
    keys = Map.keys(map)
    allowed = required ++ optional

    cond do
      not Enum.all?(required, &Map.has_key?(map, &1)) ->
        error("required operation field is missing")

      not Enum.all?(keys, &(&1 in allowed)) ->
        error("unknown operation field")

      true ->
        :ok
    end
  end

  defp exact_keys(_, _, _), do: error("operation value must be an object")

  defp snapshot_nodes(nodes) when is_list(nodes) and length(nodes) <= @max_snapshot_nodes do
    if Enum.all?(nodes, &snapshot_node?/1), do: :ok, else: error("invalid semantic snapshot node")
  end

  defp snapshot_nodes(_), do: error("snapshot nodes exceed bounds or are invalid")

  defp snapshot_node?(%{"ref" => ref, "role" => role, "name" => name, "depth" => depth} = node) do
    Map.keys(node) -- ~w(ref role name depth states) == [] and
      opaque?(ref) and bounded_string?(role) and bounded_string?(name) and
      is_integer(depth) and depth in 0..@max_snapshot_depth and
      (not Map.has_key?(node, "states") or string_list?(node["states"], 32))
  end

  defp snapshot_node?(_), do: false

  defp inaccessible_frames(frames) when is_list(frames) and length(frames) <= 256 do
    if Enum.all?(frames, &inaccessible_frame?/1),
      do: :ok,
      else: error("invalid inaccessible frame evidence")
  end

  defp inaccessible_frames(_), do: error("inaccessible_frames must be bounded")

  defp inaccessible_frame?(%{"reason" => reason} = frame) do
    Map.keys(frame) -- ~w(reason origin) == [] and
      reason in ~w(cross_origin restricted unavailable) and
      (not Map.has_key?(frame, "origin") or bounded_string?(frame["origin"]))
  end

  defp inaccessible_frame?(_), do: false

  defp http_url(value) when is_binary(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ~w(http https) and is_binary(host) ->
        :ok

      _ ->
        error("url must be absolute http(s)")
    end
  end

  defp http_url(_), do: error("url must be absolute http(s)")
  defp optional_range(map, key, _min, _max) when not is_map_key(map, key), do: :ok

  defp optional_range(map, key, min, max),
    do:
      if(is_integer(map[key]) and map[key] in min..max,
        do: :ok,
        else: error("#{key} is out of range")
      )

  defp opaque(value, name) when is_binary(value) and byte_size(value) in 1..128 do
    if value == String.trim(value),
      do: :ok,
      else: error("#{name} must be a bounded opaque string")
  end

  defp opaque(_, name), do: error("#{name} must be a bounded opaque string")
  defp opaque?(value), do: match?(:ok, opaque(value, "identity"))

  defp bounded_string(value, _name) when is_binary(value) and byte_size(value) <= @max_string,
    do: :ok

  defp bounded_string(_, name), do: error("#{name} must be a bounded string")
  defp bounded_string?(value), do: is_binary(value) and byte_size(value) <= @max_string

  defp string_list?(values, max),
    do: is_list(values) and length(values) <= max and Enum.all?(values, &bounded_string?/1)

  defp error(message), do: {:error, %{code: :malformed_message, message: message}}
end
