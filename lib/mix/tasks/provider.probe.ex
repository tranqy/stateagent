defmodule Mix.Tasks.Provider.Probe do
  use Mix.Task

  @shortdoc "Writes bounded, sanitized provider protocol evidence"

  @moduledoc """
  Probes installed provider metadata without making model requests.

      mix provider.probe
      mix provider.probe --provider codex --output tmp/provider-probes

  `--provider` is repeatable and accepts `claude`, `codex`, or `opencode`.
  The default probes all three. OpenCode must already be running; this task
  never starts it or changes its configuration.
  """

  @impl Mix.Task
  def run(args) do
    {:ok, _applications} = Application.ensure_all_started(:req)
    ensure_cancel_registry!()

    {options, rest, invalid} =
      OptionParser.parse(args,
        strict: [provider: :keep, sample: :keep, output: :string, opencode_url: :string]
      )

    if rest != [] or invalid != [],
      do: Mix.raise("invalid arguments: #{inspect(rest ++ invalid)}")

    providers = Keyword.get_values(options, :provider)
    samples = load_samples!(Keyword.get_values(options, :sample))

    probe_options =
      [
        output: Keyword.get(options, :output, "tmp/provider-probes"),
        opencode_url: Keyword.get(options, :opencode_url, "http://127.0.0.1:4096"),
        samples: samples
      ]
      |> maybe_put_providers(providers)

    case Stateagent.ProviderProbe.run(probe_options) do
      {:ok, outcomes} ->
        Enum.each(outcomes, fn outcome ->
          Mix.shell().info("#{outcome["provider"]}: #{outcome["status"]} -> #{outcome["path"]}")
        end)

        if Enum.any?(outcomes, &(&1["status"] != "available")),
          do: Mix.raise("one or more provider probes were unavailable")

      {:error, reason} ->
        Mix.raise("provider probe failed: #{inspect(reason)}")
    end
  end

  defp maybe_put_providers(options, []), do: options
  defp maybe_put_providers(options, providers), do: Keyword.put(options, :providers, providers)

  defp ensure_cancel_registry! do
    case Process.whereis(Stateagent.CancelRegistry) do
      nil ->
        {:ok, _pid} =
          Registry.start_link(keys: :duplicate, name: Stateagent.CancelRegistry)

        :ok

      _pid ->
        :ok
    end
  end

  defp load_samples!(specifications) do
    Enum.reduce(specifications, %{}, fn specification, samples ->
      case String.split(specification, ":", parts: 2) do
        [provider, path] when provider in ~w(claude codex opencode) and path != "" ->
          sample = read_sample!(path)
          Map.update(samples, provider, [sample], &(&1 ++ [sample]))

        _other ->
          Mix.raise("--sample must be PROVIDER:PATH for claude, codex, or opencode")
      end
    end)
  end

  defp read_sample!(path) do
    maximum = 2 * 1024 * 1024

    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size <= maximum ->
        %{"format" => sample_format!(path), "body" => File.read!(path)}

      {:ok, %{type: :regular}} ->
        Mix.raise("sample exceeds #{maximum} bytes")

      {:ok, _stat} ->
        Mix.raise("sample is not a regular file")

      {:error, reason} ->
        Mix.raise("could not read sample: #{:file.format_error(reason)}")
    end
  end

  defp sample_format!(path) do
    case String.downcase(Path.extname(path)) do
      ".json" -> "json"
      extension when extension in [".jsonl", ".ndjson"] -> "jsonl"
      _other -> Mix.raise("sample must use .json, .jsonl, or .ndjson")
    end
  end
end
