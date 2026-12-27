defmodule Stateagent.ProviderProbeTest do
  use ExUnit.Case, async: true

  alias Stateagent.ProviderProbe

  @codex_samples [
    %{
      "format" => "jsonl",
      "body" => """
      {"type":"item.completed","item":{"type":"command_execution","id":"cmd-1","command":"pwd","aggregated_output":"/tmp/project\\n","exit_code":0,"status":"completed"}}
      {"type":"item.completed","item":{"type":"command_execution","id":"cmd-2","command":"false","aggregated_output":"failed","exit_code":1,"status":"failed"}}
      {"type":"item.completed","item":{"type":"mcp_tool_call","id":"mcp-1","server":"docs","tool":"lookup","arguments":{"query":"Req"},"result":{"content":[{"type":"text","text":"ok"}]},"status":"completed"}}
      {"type":"item.completed","item":{"type":"mcp_tool_call","id":"mcp-2","server":"docs","tool":"lookup","arguments":{},"error":{"message":"unavailable","token":"secret"},"status":"failed"}}
      {"type":"item.completed","item":{"type":"web_search","id":"search-1","query":"Req docs","status":"completed"}}
      {"type":"tool.call","tool":{"kind":"command","name":"shell"},"call_id":"normalized-command","input":{"command":"pwd"}}
      {"type":"tool.result","tool":{"kind":"command","name":"shell"},"call_id":"normalized-command","output":"/tmp/project","failed":false}
      {"type":"tool.call","tool":{"kind":"mcp","name":"docs.lookup"},"call_id":"normalized-mcp","input":{"query":"Req"}}
      {"type":"tool.result","tool":{"kind":"mcp","name":"docs.lookup"},"call_id":"normalized-mcp","output":"failed","failed":true}
      {"type":"tool.call","tool":{"kind":"web_search","name":"web_search"},"call_id":"normalized-search","input":{"query":"Req docs"}}
      """
    }
  ]

  test "writes byte-stable, sanitized Claude and Codex evidence" do
    root = temp_root("stable")
    on_exit(fn -> File.rm_rf(root) end)

    options = [
      providers: ~w(claude codex),
      output: root,
      process_runner: Stateagent.Test.ProviderProbeProcess,
      codex_probe: Stateagent.Test.ProviderProbeCodex,
      samples: %{
        "claude" => [
          %{
            "format" => "json",
            "body" => ~s({"type":"assistant","message":{"content":"ok"},"api_key":"secret"})
          }
        ],
        "codex" => @codex_samples
      }
    ]

    assert {:ok, first} = ProviderProbe.run(options)
    first_bytes = artifact_bytes(first)
    assert {:ok, second} = ProviderProbe.run(options)
    assert artifact_bytes(second) == first_bytes

    codex = Enum.find(second, &(&1["provider"] == "codex"))
    assert codex["status"] == "available"
    assert codex["launchable"] == false
    assert length(codex["samples"]["wire"]) == 10
    refute inspect(codex) =~ "opaque-provider-selector"
    refute inspect(codex) =~ "Bearer secret"
    refute inspect(codex) =~ ~s("token" => "secret")
  end

  test "malformed JSONL produces an actionable, never-launchable artifact" do
    root = temp_root("bad")
    on_exit(fn -> File.rm_rf(root) end)

    assert {:ok, [outcome]} =
             ProviderProbe.run(
               providers: ["claude"],
               output: root,
               process_runner: Stateagent.Test.ProviderProbeProcess,
               samples: %{
                 "claude" => [%{"format" => "jsonl", "body" => "{\"ok\":true}\nnot-json\n"}]
               }
             )

    assert outcome["status"] == "unavailable"
    assert outcome["launchable"] == false
    assert outcome["samples"]["error"] == "malformed_jsonl"
    assert outcome["samples"]["line"] == 2
    assert File.exists?(outcome["path"])
  end

  test "unsupported sample errors never serialize the rejected sample body" do
    root = temp_root("unsupported")
    on_exit(fn -> File.rm_rf(root) end)

    assert {:ok, [outcome]} =
             ProviderProbe.run(
               providers: ["claude"],
               output: root,
               process_runner: Stateagent.Test.ProviderProbeProcess,
               samples: %{
                 "claude" => [
                   %{"format" => "yaml", "body" => "authorization: Bearer must-not-leak"}
                 ]
               }
             )

    assert outcome["samples"]["error"] == "unsupported_sample"
    refute File.read!(outcome["path"]) =~ "must-not-leak"
  end

  test "OpenCode uses a Req-compatible boundary and endpoint failures fail closed" do
    root = temp_root("http")
    on_exit(fn -> File.rm_rf(root) end)

    request = fn options ->
      case URI.parse(options[:url]).path do
        "/global/health" -> {:ok, %Req.Response{status: 200, body: %{"version" => "0.9.1"}}}
        "/config/providers" -> {:ok, %Req.Response{status: 200, body: %{"providers" => []}}}
        "/config" -> {:ok, %Req.Response{status: 503, body: %{"authorization" => "secret"}}}
      end
    end

    assert {:ok, [outcome]} =
             ProviderProbe.run(providers: ["opencode"], output: root, request: request)

    assert outcome["version"] == "0.9.1"
    assert outcome["status"] == "unavailable"
    assert outcome["launchable"] == false
    refute inspect(outcome) =~ "secret"
  end

  test "OpenCode omits non-JSON bodies before artifact sanitization" do
    root = temp_root("raw-http")
    on_exit(fn -> File.rm_rf(root) end)

    request = fn _options ->
      {:ok, %Req.Response{status: 500, body: "authorization=Bearer must-not-leak"}}
    end

    assert {:ok, [outcome]} =
             ProviderProbe.run(providers: ["opencode"], output: root, request: request)

    bytes = File.read!(outcome["path"])
    assert bytes =~ "[NON_JSON_BODY_OMITTED]"
    refute bytes =~ "must-not-leak"
  end

  defp artifact_bytes(outcomes) do
    Map.new(outcomes, fn outcome -> {outcome["provider"], File.read!(outcome["path"])} end)
  end

  defp temp_root(label) do
    Path.join(System.tmp_dir!(), "provider-probe-#{label}-#{System.unique_integer([:positive])}")
  end
end
