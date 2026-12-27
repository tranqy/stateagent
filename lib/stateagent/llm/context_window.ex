defmodule Stateagent.LLM.ContextWindow do
  @moduledoc """
  Per-model context-window sizes and request-size estimates.

  The window for a model is resolved, first match wins, from:

    1. the `:context_window` option (a positive integer, in tokens);
    2. `config :stateagent, :context_windows, %{"model-id" => tokens}`;
    3. `config :stateagent, :default_context_window, tokens`;
    4. a conservative fallback of #{32_768} tokens.

  The fallback is deliberately small: overestimating a window lets a request
  overflow, while underestimating only integrates earlier than needed.

  Estimates use the same heuristic as the native recent-turn bound: about
  four bytes of JSON per token. They are a backstop, not a tokenizer.
  """

  @fallback_window 32_768
  @bytes_per_token 4

  @doc "The fallback window, in tokens, used when nothing is configured."
  def fallback, do: @fallback_window

  @doc "The context window for `model`, in tokens."
  @spec for_model(String.t() | nil, keyword()) :: pos_integer()
  def for_model(model, opts \\ []) do
    configured = Application.get_env(:stateagent, :context_windows, %{})

    [
      Keyword.get(opts, :context_window),
      is_map(configured) && Map.get(configured, model),
      Application.get_env(:stateagent, :default_context_window)
    ]
    |> Enum.find(@fallback_window, &(is_integer(&1) and &1 > 0))
  end

  @doc "Estimated tokens for a JSON-encodable term (messages, tool definitions)."
  @spec estimate_tokens(term()) :: non_neg_integer()
  def estimate_tokens(term) do
    bytes = term |> Jason.encode!() |> byte_size()
    div(bytes + @bytes_per_token - 1, @bytes_per_token)
  end
end
