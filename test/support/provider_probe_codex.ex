defmodule Stateagent.Test.ProviderProbeCodex do
  @moduledoc """
  Stub Codex probe returning a canned model catalog.
  """

  def models(_opts) do
    {:ok,
     %{
       version: "codex 1.2.3",
       response: %{
         "data" => [
           %{
             "id" => "gpt-test",
             "displayName" => "Test",
             "provider_value" => "opaque-provider-selector"
           }
         ]
       },
       raw: %{"authorization" => "Bearer secret"}
     }}
  end
end
