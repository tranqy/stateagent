defmodule Stateagent.Test.CapabilityCodexProbe do
  @moduledoc false

  def models(opts) do
    case Keyword.fetch!(opts, :codex_fixture) do
      :live ->
        response = %{
          "data" => [
            %{
              "id" => "gpt-5.3-codex",
              "model" => "gpt-5.3-codex-2026-08-01",
              "displayName" => "GPT-5.3 Codex",
              "description" => "Coding model",
              "hidden" => false,
              "isDefault" => true,
              "supportedReasoningEfforts" => []
            },
            %{
              "id" => "gpt-5.2-codex",
              "model" => "gpt-5.2-codex",
              "displayName" => "GPT-5.2 Codex",
              "description" => "Previous coding model",
              "hidden" => false,
              "isDefault" => false,
              "supportedReasoningEfforts" => []
            }
          ],
          "nextCursor" => nil
        }

        {:ok,
         %{
           version: "codex-cli/0.149.1",
           response: response,
           raw: %{initialize: %{"userAgent" => "codex-cli/0.149.1"}, model_list: response}
         }}

      :empty ->
        {:ok, %{version: "codex-cli/0.149.1", response: %{"data" => []}, raw: %{}}}

      :malformed ->
        {:ok, %{version: "codex-cli/0.149.1", response: %{"models" => []}, raw: %{}}}

      :missing ->
        {:error, {:executable_not_found, "codex"}}

      :failed ->
        {:error, {:app_server_timeout, []}}
    end
  end
end
