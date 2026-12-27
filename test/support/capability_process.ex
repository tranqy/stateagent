defmodule Stateagent.Test.CapabilityProcess do
  @moduledoc false

  def run(_executable, args, opts) do
    fixture = opts |> Keyword.get(:env, []) |> Keyword.fetch!(:capability_fixture)

    case {fixture, args} do
      {fixture, ["--version"]} when fixture in [:claude_live, :unknown_permission] ->
        {:ok, %{status: 0, stdout: "2.1.246 (Claude Code)\n"}}

      {:claude_live, ["--help"]} ->
        {:ok,
         %{
           status: 0,
           stdout: """
           --model <model> Model for the current session. Provide an alias (e.g. 'fable', 'opus', or 'sonnet').
           --permission-mode <mode> Permission mode (choices: "acceptEdits", "auto", "bypassPermissions", "manual", "dontAsk", "plan")
           --plugin-dir <path> Plugins
           """
         }}

      {:unknown_permission, ["--help"]} ->
        {:ok,
         %{
           status: 0,
           stdout: """
           --model <model> Model for the current session. Provide an alias (e.g. 'fable', 'opus', or 'sonnet').
           --permission-mode <mode> Permission mode (choices: "plan", "futureAutonomy")
           """
         }}

      {:malformed, ["--version"]} ->
        {:ok, %{status: 0, stdout: "2.1.246 (Claude Code)\n"}}

      {:malformed_version, ["--version"]} ->
        {:ok, %{status: 0, stdout: "unknown-version\n"}}

      {:malformed, ["--help"]} ->
        {:ok, %{status: 0, stdout: "--model <model>\n"}}

      {:empty, ["--version"]} ->
        {:ok, %{status: 0, stdout: "2.1.246 (Claude Code)\n"}}

      {:empty, ["--help"]} ->
        {:ok, %{status: 0, stdout: ""}}

      {:missing, _args} ->
        {:error, {:executable_not_found, "claude"}}

      {:failed, _args} ->
        {:ok, %{status: 1, stdout: "probe failed"}}
    end
  end
end
