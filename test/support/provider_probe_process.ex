defmodule Stateagent.Test.ProviderProbeProcess do
  @moduledoc """
  Stub process probe returning canned `--version`/`--help` output.
  """

  @behaviour Stateagent.Runner.CapabilityDiscovery.Process

  @impl true
  def run(executable, ["--version"], _opts),
    do: {:ok, %{status: 0, stdout: executable <> " 1.2.3\n"}}

  def run(_executable, ["--help"], _opts),
    do: {:ok, %{status: 0, stdout: "--model <MODEL> --permission-mode <default|plan>\n"}}
end
