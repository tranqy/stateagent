defmodule Stateagent.ProviderFixtureTest do
  use ExUnit.Case, async: true

  alias Stateagent.ProviderFixture
  alias Stateagent.ProviderProbe.Artifact
  alias Stateagent.Runner.Claude.Provider, as: ClaudeProvider
  alias Stateagent.Runner.Codex.Provider, as: CodexProvider
  alias Stateagent.Runner.OpenCode.Provider, as: OpenCodeProvider

  test "the checked-in corpus validates and is byte-stable" do
    assert :ok = ProviderFixture.validate()

    for path <- fixture_paths() do
      fixture = ProviderFixture.load!(path)
      absolute = Path.join(ProviderFixture.root(), path)
      assert File.read!(absolute) == Artifact.encode!(fixture)
    end

    manifest = ProviderFixture.load!("manifest.json")

    assert File.read!(Path.join(ProviderFixture.root(), "manifest.json")) ==
             Artifact.encode!(manifest)
  end

  test "Claude stream fixture preserves normalized tool and transcript behavior" do
    wire = ProviderFixture.load!("claude/2.1.0/stream-json.json")["data"]["wire"]

    {state, events} = consume(wire, ClaudeProvider, ClaudeProvider.initial_state(nil))

    assert Enum.map(events, &elem(&1, 0)) == ~w(llm.response tool.call tool.result)
    assert {:ok, "session-fixture", "Done", "stop"} = ClaudeProvider.outcome(0, state)
  end

  test "Codex normalized fixture covers successful and failed command and MCP results" do
    wire = ProviderFixture.load!("codex/0.91.0/exec-json.json")["data"]["wire"]
    {state, events} = consume(wire, CodexProvider, CodexProvider.initial_state(nil))

    calls = for {"tool.call", payload} <- events, do: payload
    results = for {"tool.result", payload} <- events, do: payload

    assert Enum.map(calls, & &1["name"]) == [
             "command_execution",
             "command_execution",
             "filesystem.read",
             "filesystem.read",
             "web_search"
           ]

    assert Enum.map(results, & &1["is_error"]) == [false, true, false, true, false]
    assert {:ok, "thread-fixture", "Done", "stop"} = CodexProvider.outcome(0, state)
  end

  test "legacy Codex records remain wire-only" do
    wire = ProviderFixture.load!("codex/0.91.0/legacy-exec-json.json")["data"]["wire"]
    {state, events} = consume(wire, CodexProvider, CodexProvider.initial_state("thread-fixture"))

    assert events == []
    assert state.thread_id == "thread-fixture"
  end

  test "OpenCode HTTP response fixture normalizes transcript and usage" do
    response =
      ProviderFixture.load!("opencode/1.0.170/http.json")["data"]["wire"][
        "prompt_response"
      ]

    assert {:ok, normalized} = OpenCodeProvider.normalize_prompt(response, turn: 2)
    assert normalized.final_text == "Hello world"
    assert normalized.stop_reason == "stop"

    assert {"llm.response", %{"raw" => raw, "turn" => 2}} = normalized.event
    assert raw["usage"] == %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
  end

  test "validation reports malformed JSON with the fixture file" do
    root = copy_corpus()
    path = Path.join(root, "claude/2.1.0/probe.json")
    File.write!(path, "{")

    assert {:error, errors} = ProviderFixture.validate(root)
    assert Enum.any?(errors, &(&1.file == path and &1.reason =~ "malformed JSON"))
  end

  test "validation rejects unsupported schemas and duplicate identities" do
    root = copy_corpus()
    manifest_path = Path.join(root, "manifest.json")
    manifest = Jason.decode!(File.read!(manifest_path))
    duplicate = hd(manifest["fixtures"])
    write_json(manifest_path, %{manifest | "fixtures" => [duplicate | manifest["fixtures"]]})

    fixture_path = Path.join(root, duplicate["file"])
    fixture = Jason.decode!(File.read!(fixture_path))
    write_json(fixture_path, %{fixture | "schema_version" => 99})

    assert {:error, errors} = ProviderFixture.validate(root)
    assert Enum.any?(errors, &(&1.reason =~ "duplicate fixture identity"))
    assert Enum.any?(errors, &(&1.reason =~ "unsupported fixture schema"))
  end

  test "validation rejects manifest paths that escape the fixture root" do
    root = copy_corpus()
    manifest_path = Path.join(root, "manifest.json")
    manifest = Jason.decode!(File.read!(manifest_path))
    [entry | rest] = manifest["fixtures"]

    write_json(manifest_path, %{
      manifest
      | "fixtures" => [%{entry | "file" => "../../etc/passwd"} | rest]
    })

    assert {:error, errors} = ProviderFixture.validate(root)

    assert Enum.any?(errors, fn error ->
             error.reason == "path must be relative and remain inside fixture root"
           end)
  end

  test "validation rejects recursive secrets, headers, private carriers, paths, and unavailable current evidence" do
    forbidden = [
      {["data", "nested", "api_key"], "secret-value", "credential-bearing key"},
      {["data", "nested", "headers"], %{"x-safe" => "value"}, "credential-bearing key"},
      {["data", "nested", "provider_value"], "opaque", "adapter-private carrier"},
      {["data", "nested", "workspace"], "/etc/private-config", "absolute local paths"},
      {["data", "nested", "status"], "unavailable", "unavailable evidence"}
    ]

    for {keys, value, expected} <- forbidden do
      root = copy_corpus()
      path = Path.join(root, "claude/2.1.0/probe.json")
      fixture = Jason.decode!(File.read!(path))
      fixture = put_in(fixture, ["data", "nested"], %{})
      write_json(path, put_in(fixture, keys, value))

      assert {:error, errors} = ProviderFixture.validate(root)
      assert Enum.any?(errors, &String.contains?(&1.reason, expected))
    end
  end

  defp consume(wire, provider, state) do
    Enum.reduce(wire, {state, []}, fn record, {state, events} ->
      {state, new_events} = provider.consume(record, state)
      {state, events ++ new_events}
    end)
  end

  defp fixture_paths do
    ProviderFixture.load!("manifest.json")["fixtures"] |> Enum.map(& &1["file"])
  end

  defp copy_corpus do
    root = Path.join(System.tmp_dir!(), "provider-fixtures-#{System.unique_integer([:positive])}")
    File.cp_r!(ProviderFixture.root(), root)
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  defp write_json(path, value), do: File.write!(path, Artifact.encode!(value))
end
