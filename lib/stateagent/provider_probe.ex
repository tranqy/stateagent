defmodule Stateagent.ProviderProbe do
  @moduledoc """
  Bounded, read-only protocol evidence probes for external runners.

  Probes collect only version/help/capability surfaces. Model inference is
  never requested. Optional sample JSON/JSONL is supplied by the operator (or
  by tests) and is parsed and sanitized before it reaches an artifact.
  """

  alias Stateagent.ProviderProbe.Artifact
  alias Stateagent.Redaction
  alias Stateagent.Runner.CapabilityDiscovery.Process
  alias Stateagent.Runner.Codex.AppServerProbe

  @schema_version 1
  @providers ~w(claude codex opencode)
  @process_opts ~w(probe_timeout max_line_bytes max_output_bytes cleanup_grace cancel_id on_spawn on_cleanup env)a

  @type outcome :: %{required(String.t()) => term()}

  @spec run(keyword()) :: {:ok, [outcome()]} | {:error, term()}
  def run(opts \\ []) do
    providers = Keyword.get(opts, :providers, @providers)
    output = Keyword.get(opts, :output, "tmp/provider-probes")

    with :ok <- validate_providers(providers) do
      outcomes =
        Enum.map(providers, fn provider ->
          artifact = probe(provider, opts) |> Redaction.redact()

          case Artifact.write(artifact, output) do
            {:ok, path} ->
              Map.put(artifact, "path", path)

            {:error, reason} ->
              Map.merge(artifact, %{
                "status" => "unavailable",
                "launchable" => false,
                "write_error" => inspect(reason)
              })
          end
        end)

      {:ok, outcomes}
    end
  end

  @spec probe(String.t(), keyword()) :: outcome()
  def probe("claude", opts) do
    base = process_provider("claude", ["--version"], ["--help"], opts)

    finalize(
      "claude",
      base["version"],
      [base["evidence"]],
      samples("claude", opts),
      base["status"] == "available"
    )
  end

  def probe("codex", opts) do
    base = process_provider("codex", ["--version"], ["--help"], opts)
    probe = Keyword.get(opts, :codex_probe, AppServerProbe)

    capability =
      case probe.models(codex_probe_opts(opts)) do
        {:ok, result} -> %{"status" => "available", "evidence" => result}
        {:error, reason} -> failure(reason)
      end

    finalize(
      "codex",
      base["version"],
      [base["evidence"], %{"kind" => "capability", "result" => capability}],
      samples("codex", opts),
      base["status"] == "available" and capability["status"] == "available"
    )
  end

  def probe("opencode", opts) do
    request = Keyword.get(opts, :request, &Req.get/1)

    base_url =
      opts |> Keyword.get(:opencode_url, "http://127.0.0.1:4096") |> String.trim_trailing("/")

    req_options = Keyword.get(opts, :req_options, [])

    endpoints =
      Enum.map(["/global/health", "/config/providers", "/config"], fn endpoint ->
        request_options =
          [url: base_url <> endpoint, receive_timeout: 1_000, retry: false] ++ req_options

        result =
          case request.(request_options) do
            {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
              %{"status" => "available", "http_status" => status, "body" => safe_http_body(body)}

            {:ok, %Req.Response{status: status, body: body}} ->
              %{
                "status" => "unavailable",
                "http_status" => status,
                "error_body" => safe_http_body(body)
              }

            {:error, reason} ->
              failure(reason)
          end

        %{"kind" => "endpoint", "endpoint" => endpoint, "result" => result}
      end)

    available? = Enum.all?(endpoints, &(get_in(&1, ["result", "status"]) == "available"))
    version = opencode_version(endpoints)
    finalize("opencode", version, endpoints, samples("opencode", opts), available?)
  rescue
    error ->
      finalize(
        "opencode",
        "unknown",
        [%{"kind" => "probe", "result" => failure(error)}],
        samples("opencode", opts),
        false
      )
  end

  defp process_provider(provider, version_args, help_args, opts) do
    process = Keyword.get(opts, :process_runner, Process)
    executable = Keyword.get(opts, executable_option(provider), provider)
    process_opts = Keyword.take(opts, @process_opts)
    version = command(process, executable, version_args, process_opts)
    help = command(process, executable, help_args, process_opts)
    available? = version["status"] == "available" and help["status"] == "available"

    parsed_version =
      if version["status"] == "available", do: String.trim(version["stdout"]), else: "unknown"

    %{
      "provider" => provider,
      "version" => parsed_version,
      "status" => if(available?, do: "available", else: "unavailable"),
      "evidence" => %{"kind" => "process", "version" => version, "help" => help}
    }
  end

  defp command(process, executable, args, opts) do
    case process.run(executable, args, opts) do
      {:ok, %{status: 0, stdout: stdout}} ->
        %{"status" => "available", "stdout" => stdout}

      {:ok, %{status: status, stdout: stdout}} ->
        %{"status" => "unavailable", "exit_status" => status, "stdout" => stdout}

      {:error, reason} ->
        failure(reason)
    end
  end

  defp finalize(provider, version, evidence, sample_result, available?) do
    sample_ok? = sample_result["status"] == "available"

    %{
      "schema_version" => @schema_version,
      "provider" => provider,
      "version" => version || "unknown",
      "status" => if(available? and sample_ok?, do: "available", else: "unavailable"),
      "launchable" => false,
      "evidence" => evidence,
      "samples" => sample_result
    }
  end

  defp samples(provider, opts) do
    samples = opts |> Keyword.get(:samples, %{}) |> Map.get(provider, [])

    Enum.reduce_while(samples, {:ok, []}, fn sample, {:ok, parsed} ->
      case parse_sample(sample) do
        {:ok, value} -> {:cont, {:ok, parsed ++ value}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, values} -> %{"status" => "available", "wire" => values}
      {:error, reason} -> failure(reason) |> Map.put("wire", [])
    end
  end

  defp parse_sample(%{"format" => "json", "body" => body}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, value} -> {:ok, [%{"format" => "json", "wire" => value}]}
      {:error, error} -> {:error, {:malformed_json, Exception.message(error)}}
    end
  end

  defp parse_sample(%{"format" => "jsonl", "body" => body}) when is_binary(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {line, number}, {:ok, parsed} ->
      case Jason.decode(line) do
        {:ok, value} ->
          {:cont, {:ok, parsed ++ [%{"format" => "jsonl", "line" => number, "wire" => value}]}}

        {:error, error} ->
          {:halt, {:error, {:malformed_jsonl, number, Exception.message(error)}}}
      end
    end)
  end

  defp parse_sample(sample), do: {:error, {:unsupported_sample, sample}}

  defp opencode_version(endpoints) do
    endpoints
    |> Enum.find_value(fn
      %{"endpoint" => "/global/health", "result" => %{"body" => %{"version" => version}}} ->
        version

      _other ->
        nil
    end)
    |> case do
      version when is_binary(version) -> version
      _other -> "unknown"
    end
  end

  defp codex_probe_opts(opts) do
    opts
    |> Keyword.take([
      :codex_executable,
      :probe_timeout,
      :probe_max_line_bytes,
      :probe_max_lines,
      :probe_max_total_bytes,
      :cleanup_grace,
      :cancel_id,
      :on_spawn,
      :on_cleanup,
      :env
    ])
  end

  defp failure(reason), do: Map.put(error_summary(reason), "status", "unavailable")

  defp error_summary({:malformed_jsonl, line, _message}),
    do: %{"error" => "malformed_jsonl", "line" => line}

  defp error_summary({:malformed_json, _message}), do: %{"error" => "malformed_json"}
  defp error_summary({:unsupported_sample, _sample}), do: %{"error" => "unsupported_sample"}

  defp error_summary({tag, limit}) when is_atom(tag) and is_integer(limit),
    do: %{"error" => Atom.to_string(tag), "limit" => limit}

  defp error_summary({tag, _detail}) when is_atom(tag), do: %{"error" => Atom.to_string(tag)}
  defp error_summary(%{__struct__: module}), do: %{"error" => inspect(module)}
  defp error_summary(_reason), do: %{"error" => "probe_failed"}

  defp safe_http_body(body) when is_map(body) or is_list(body), do: body
  defp safe_http_body(_body), do: "[NON_JSON_BODY_OMITTED]"

  defp executable_option("claude"), do: :claude_executable
  defp executable_option("codex"), do: :codex_executable

  defp validate_providers(providers) when is_list(providers) do
    case providers -- @providers do
      [] -> :ok
      unsupported -> {:error, {:unsupported_providers, unsupported}}
    end
  end

  defp validate_providers(other), do: {:error, {:invalid_providers, other}}
end
