defmodule Stateagent.Browser.Capabilities do
  @moduledoc "Frozen browser-host capability snapshot contract for protocol v1."

  alias Stateagent.Browser.Protocol

  @snapshot_fidelities ~w(dom_aria_derived)
  @background_modes ~w(persistent)

  def validate_hello(%{"host" => host, "capabilities" => capabilities}) do
    with :ok <- validate_host(host),
         :ok <- validate(capabilities),
         :ok <- validate_hash(capabilities) do
      :ok
    end
  end

  def validate_hello(_), do: error("hello body must contain host and capabilities")

  def validate_welcome(%{"accepted_protocol_version" => 1, "capability_hash" => hash})
      when is_binary(hash) and byte_size(hash) == 64,
      do: :ok

  def validate_welcome(_), do: error("welcome body is invalid")

  def validate(capabilities) when is_map(capabilities) do
    with :ok <- member(capabilities, "status", ["available"]),
         :ok <- truth(capabilities, "explicit_tab_attachment", true),
         :ok <- truth(capabilities, "navigate", true),
         :ok <- semantic_snapshot(capabilities["semantic_snapshot"]),
         :ok <- viewport_screenshot(capabilities["viewport_screenshot"]),
         :ok <- truth(capabilities, "synthetic_dom_events", false),
         :ok <- truth(capabilities, "native_input", false),
         :ok <- truth(capabilities, "internal_accessibility_tree", false),
         :ok <- truth(capabilities, "arbitrary_evaluation", false),
         :ok <- truth(capabilities, "cdp_transport", false),
         :ok <- integer(capabilities, "manifest_version", 2),
         :ok <- member(capabilities, "background_mode", @background_modes),
         :ok <- firefox(capabilities["firefox"]),
         :ok <- string_list(capabilities["effective_origin_grants"], "effective_origin_grants") do
      :ok
    end
  end

  def validate(_), do: error("capabilities must be an object")

  def hash(capabilities) when is_map(capabilities) do
    Protocol.canonical_hash(capabilities)
  end

  def hash(_), do: {:error, :invalid_capabilities}

  defp validate_hash(%{"capability_hash" => announced} = capabilities) do
    with {:ok, computed} <- capabilities |> Map.delete("capability_hash") |> hash() do
      if is_binary(announced) and byte_size(announced) == 64 and
           Plug.Crypto.secure_compare(announced, computed),
         do: :ok,
         else: error("capability_hash mismatch")
    end
  end

  defp validate_hash(_), do: error("capability_hash is required")

  defp validate_host(%{"name" => name, "version" => version, "instance_id" => id})
       when is_binary(name) and is_binary(version) and is_binary(id) and byte_size(id) in 1..128,
       do: :ok

  defp validate_host(_), do: error("host identity is invalid")

  defp semantic_snapshot(%{
         "supported" => true,
         "fidelity" => fidelity,
         "max_nodes" => nodes,
         "max_depth" => depth
       })
       when fidelity in @snapshot_fidelities and is_integer(nodes) and nodes in 1..10_000 and
              is_integer(depth) and depth in 1..128,
       do: :ok

  defp semantic_snapshot(_), do: error("semantic_snapshot bounds/fidelity are invalid")

  defp viewport_screenshot(%{"supported" => true, "max_bytes" => bytes})
       when is_integer(bytes) and bytes in 1..10_000_000, do: :ok

  defp viewport_screenshot(_), do: error("viewport_screenshot is invalid")

  defp firefox(%{"minimum_version" => min, "observed_version" => observed})
       when is_binary(min) and is_binary(observed), do: :ok

  defp firefox(_), do: error("firefox version evidence is invalid")

  defp truth(map, key, expected),
    do: if(map[key] === expected, do: :ok, else: error("#{key} must be #{expected}"))

  defp integer(map, key, expected),
    do: if(map[key] === expected, do: :ok, else: error("#{key} must be #{expected}"))

  defp member(map, key, values),
    do: if(map[key] in values, do: :ok, else: error("#{key} is unsupported"))

  defp string_list(values, _name) when is_list(values) and length(values) <= 256 do
    if Enum.all?(values, &(is_binary(&1) and byte_size(&1) <= 2_048)),
      do: :ok,
      else: error("origin grants are invalid")
  end

  defp string_list(_, name), do: error("#{name} must be a bounded string array")
  defp error(message), do: {:error, %{code: :malformed_message, message: message}}
end
