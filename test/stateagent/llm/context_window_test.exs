defmodule Stateagent.LLM.ContextWindowTest do
  use ExUnit.Case, async: false

  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.LLM.ContextWindow

  setup do
    windows = Application.get_env(:stateagent, :context_windows)
    default = Application.get_env(:stateagent, :default_context_window)

    on_exit(fn ->
      restore(:context_windows, windows)
      restore(:default_context_window, default)
    end)

    Application.delete_env(:stateagent, :context_windows)
    Application.delete_env(:stateagent, :default_context_window)
    {:ok, configured_windows: windows}
  end

  test "the configured default model resolves to its configured window", %{
    configured_windows: windows
  } do
    Application.put_env(:stateagent, :context_windows, windows)

    assert ContextWindow.for_model(ChatCompletions.default_model()) == 1_048_576
    assert ContextWindow.for_model("accounts/fireworks/models/kimi-k3") == 1_048_576
  end

  test "falls back to a conservative window when nothing is configured" do
    assert ContextWindow.for_model("any/model") == ContextWindow.fallback()
    assert ContextWindow.fallback() == 32_768
  end

  test "resolves option, then per-model config, then the configured default" do
    Application.put_env(:stateagent, :context_windows, %{"big/model" => 200_000})
    Application.put_env(:stateagent, :default_context_window, 64_000)

    assert ContextWindow.for_model("big/model", context_window: 8_000) == 8_000
    assert ContextWindow.for_model("big/model") == 200_000
    assert ContextWindow.for_model("other/model") == 64_000
  end

  test "ignores invalid values" do
    Application.put_env(:stateagent, :context_windows, %{"bad/model" => 0})

    assert ContextWindow.for_model("bad/model", context_window: -1) == ContextWindow.fallback()
  end

  test "estimates about four bytes of JSON per token" do
    assert ContextWindow.estimate_tokens(String.duplicate("a", 398)) == 100
    assert ContextWindow.estimate_tokens([]) == 1
  end

  defp restore(key, nil), do: Application.delete_env(:stateagent, key)
  defp restore(key, value), do: Application.put_env(:stateagent, key, value)
end
