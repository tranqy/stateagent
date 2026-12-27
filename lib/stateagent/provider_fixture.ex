defmodule Stateagent.ProviderFixture do
  @moduledoc """
  Loader and fail-closed validator for reviewed provider protocol fixtures.

  Golden fixtures are deliberately stricter than probe staging artifacts: they
  may only contain reviewed, available evidence and never contain credential or
  adapter-private carriers, even when their values appear redacted.
  """

  @schema_version 1
  @providers ~w(claude codex opencode)
  @statuses ~w(current historical)
  @private_keys ~w(provider_value providervalue invocationvalue invocationargs adaptervalue)
  @sensitive_keys ~w(
    apikey accesskey secretkey clientsecret token accesstoken refreshtoken
    authorization proxyauthorization auth credentials credential password
    headers header cookie cookies setcookie xapikey anthropicapikey openaiapikey
  )

  @type validation_error :: %{file: String.t(), path: String.t(), reason: String.t()}

  @spec root() :: Path.t()
  def root, do: Application.app_dir(:stateagent, "priv/provider_fixtures")

  @spec validate(Path.t()) :: :ok | {:error, [validation_error()]}
  def validate(root \\ root()) do
    manifest_path = Path.join(root, "manifest.json")

    with {:ok, manifest} <- decode(manifest_path) do
      errors =
        validation_errors(validate_manifest(manifest, manifest_path)) ++
          validation_errors(validate_entries(manifest["fixtures"] || [], root))

      if errors == [], do: :ok, else: {:error, errors}
    else
      {:error, error} -> {:error, [error]}
    end
  end

  @spec load!(String.t(), Path.t()) :: map()
  def load!(relative_path, root \\ root()) do
    path = safe_path!(root, relative_path)

    case decode(path) do
      {:ok, fixture} -> fixture
      {:error, error} -> raise ArgumentError, format_error(error)
    end
  end

  @spec format_error(validation_error()) :: String.t()
  def format_error(error),
    do: "#{error.file}:#{error.path}: #{error.reason}"

  defp validate_manifest(%{"schema_version" => @schema_version, "fixtures" => entries}, file)
       when is_list(entries) do
    errors = recursive_errors(entries, file, ["fixtures"]) ++ duplicate_errors(entries, file)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp validate_manifest(%{"schema_version" => version}, file),
    do: {:error, error(file, "schema_version", "unsupported fixture schema #{inspect(version)}")}

  defp validate_manifest(_manifest, file),
    do: {:error, error(file, "$", "manifest must contain schema_version and fixtures")}

  defp validate_entries(entries, root) when is_list(entries) do
    errors =
      Enum.flat_map(entries, fn entry ->
        case validate_entry(entry, root) do
          :ok -> []
          {:error, entry_errors} -> List.wrap(entry_errors)
        end
      end)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp validate_entries(_entries, _root),
    do: {:error, error("manifest.json", "fixtures", "must be a list")}

  defp validate_entry(entry, root) when is_map(entry) do
    file = Map.get(entry, "file", "<missing>")
    metadata_errors = entry_errors(entry, file)

    fixture_errors =
      if metadata_errors == [] do
        path = safe_path(root, file)

        case path && decode(path) do
          {:ok, fixture} -> fixture_errors(entry, fixture, file)
          {:error, decode_error} -> [decode_error]
          nil -> [error(file, "file", "path must be relative and remain inside fixture root")]
        end
      else
        []
      end

    case metadata_errors ++ fixture_errors do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp validate_entry(_entry, _root),
    do: {:error, error("manifest.json", "fixtures", "each fixture entry must be an object")}

  defp entry_errors(entry, file) do
    required_string_errors(
      entry,
      ~w(provider provider_version protocol name file review source),
      file
    ) ++
      enum_errors(entry, file) ++ recursive_errors(entry, "manifest.json", ["fixtures", file])
  end

  defp enum_errors(entry, file) do
    []
    |> maybe_error(entry["provider"] in @providers, file, "provider", "unknown provider")
    |> maybe_error(
      entry["status"] in @statuses,
      file,
      "status",
      "status must be current or historical"
    )
  end

  defp fixture_errors(entry, fixture, file) do
    required =
      required_string_errors(fixture, ~w(provider provider_version protocol name status), file)

    identity_errors =
      ~w(provider provider_version protocol name status)
      |> Enum.flat_map(fn key ->
        if fixture[key] == entry[key],
          do: [],
          else: [error(file, key, "does not match manifest value #{inspect(entry[key])}")]
      end)

    schema_errors =
      if fixture["schema_version"] == @schema_version,
        do: [],
        else: [
          error(
            file,
            "schema_version",
            "unsupported fixture schema #{inspect(fixture["schema_version"])}"
          )
        ]

    availability_errors =
      if fixture["status"] == "current" and unavailable?(fixture["data"]),
        do: [error(file, "data", "unavailable evidence cannot be promoted as current")],
        else: []

    required ++
      identity_errors ++
      schema_errors ++
      availability_errors ++
      recursive_errors(fixture, file, [])
  end

  defp unavailable?(%{"status" => "unavailable"}), do: true

  defp unavailable?(map) when is_map(map),
    do: Enum.any?(map, fn {_key, value} -> unavailable?(value) end)

  defp unavailable?(list) when is_list(list), do: Enum.any?(list, &unavailable?/1)
  defp unavailable?(_value), do: false

  defp required_string_errors(map, keys, file) do
    Enum.flat_map(keys, fn key ->
      if is_binary(map[key]) and String.trim(map[key]) != "",
        do: [],
        else: [error(file, key, "is required and must be a non-empty string")]
    end)
  end

  defp duplicate_errors(entries, file) do
    entries
    |> Enum.filter(&is_map/1)
    |> Enum.group_by(&Map.take(&1, ~w(provider provider_version protocol name)))
    |> Enum.flat_map(fn {identity, matches} ->
      if length(matches) > 1,
        do: [error(file, "fixtures", "duplicate fixture identity #{inspect(identity)}")],
        else: []
    end)
  end

  defp recursive_errors(value, file, path) when is_map(value) do
    Enum.flat_map(value, fn {key, nested} ->
      normalized = normalize_key(key)

      cond do
        private_key?(normalized) ->
          [error(file, join(path ++ [to_string(key)]), "adapter-private carrier is forbidden")]

        sensitive_key?(normalized) ->
          [error(file, join(path ++ [to_string(key)]), "credential-bearing key is forbidden")]

        local_path?(nested) ->
          [error(file, join(path ++ [to_string(key)]), "absolute local paths are forbidden")]

        true ->
          recursive_errors(nested, file, path ++ [to_string(key)])
      end
    end)
  end

  defp recursive_errors(value, file, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.flat_map(fn {nested, index} -> recursive_errors(nested, file, path ++ [index]) end)
  end

  defp recursive_errors(_value, _file, _path), do: []

  defp sensitive_key?(key),
    do:
      key in @sensitive_keys or String.ends_with?(key, "apikey") or
        String.ends_with?(key, "token") or String.ends_with?(key, "secret") or
        String.ends_with?(key, "credential") or String.ends_with?(key, "password")

  defp private_key?(key), do: key in @private_keys

  defp local_path?(value) when is_binary(value),
    do: Path.type(value) == :absolute or Regex.match?(~r/^[a-zA-Z]:[\\\/]/, value)

  defp local_path?(_value), do: false

  defp decode(path) do
    with {:ok, body} <- File.read(path),
         {:ok, value} <- Jason.decode(body) do
      {:ok, value}
    else
      {:error, %Jason.DecodeError{} = decode_error} ->
        {:error, error(path, "$", "malformed JSON: #{Exception.message(decode_error)}")}

      {:error, reason} ->
        {:error, error(path, "$", "cannot read fixture: #{:file.format_error(reason)}")}
    end
  end

  defp safe_path(root, relative) when is_binary(relative) do
    expanded_root = Path.expand(root)
    expanded = Path.expand(relative, expanded_root)

    if expanded != expanded_root and String.starts_with?(expanded, expanded_root <> "/"),
      do: expanded,
      else: nil
  end

  defp safe_path(_root, _relative), do: nil

  defp safe_path!(root, relative) do
    safe_path(root, relative) ||
      raise ArgumentError, "fixture path must remain inside fixture root"
  end

  defp normalize_key(key),
    do: key |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  defp join(path), do: Enum.map_join(path, ".", &to_string/1)

  defp error(file, path, reason), do: %{file: file, path: path, reason: reason}

  defp maybe_error(errors, true, _file, _path, _reason), do: errors
  defp maybe_error(errors, false, file, path, reason), do: [error(file, path, reason) | errors]

  defp validation_errors(:ok), do: []
  defp validation_errors({:error, errors}), do: List.wrap(errors)
end
