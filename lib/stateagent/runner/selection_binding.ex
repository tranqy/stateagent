defmodule Stateagent.Runner.SelectionBinding do
  @moduledoc """
  Shared fail-closed chain for binding adapter-private selection values.

  Every provider adapter translates the same provider-neutral selection policy
  into its own command surface, but the sequence is identical: fetch the
  adapter-private values, validate the model, validate the permission mode,
  reject competing legacy options and raw pass-through arguments, then bind the
  effective model. This module runs that sequence once and delegates the
  provider-specific steps through a callback set, so the ordering and error
  vocabulary cannot drift between providers.

  Callbacks receive and return opaque provider terms; nothing here interprets
  a runner's provider dialect.
  """

  alias Stateagent.Runner.SelectionPolicy

  @typedoc "Provider-specific steps in the shared validation chain."
  @type callbacks :: %{
          required(:validate_model) => (term() -> :ok | {:error, term()}),
          required(:validate_permission) => (term() -> :ok | {:ok, term()} | {:error, term()}),
          required(:reject_conflicts) => (keyword(), term(), term() -> :ok | {:error, term()}),
          required(:reject_raw_arguments) => (keyword() -> :ok | {:error, term()}),
          required(:finish) => (keyword(), term(), term(), term() ->
                                  {:ok, keyword()} | {:error, term()})
        }

  @doc "Runs the shared chain for `runner_id` using `callbacks`."
  @spec bind(keyword(), String.t(), callbacks()) :: {:ok, keyword()} | {:error, term()}
  def bind(opts, runner_id, callbacks) when is_list(opts) and is_binary(runner_id) do
    with {:ok, %{model: model, permission_mode: permission_mode}} <-
           SelectionPolicy.provider_values(opts, runner_id),
         :ok <- callbacks.validate_model.(model),
         {:ok, derived} <- permission_result(callbacks.validate_permission.(permission_mode)),
         :ok <- callbacks.reject_conflicts.(opts, model, permission_mode),
         :ok <- callbacks.reject_raw_arguments.(opts) do
      callbacks.finish.(opts, model, permission_mode, derived)
    end
  end

  @doc "Validates that a provider selection value is a non-empty binary."
  @spec validate_binary(atom(), String.t(), term()) :: :ok | {:error, term()}
  def validate_binary(_kind, _runner_id, value) when is_binary(value) and value != "", do: :ok

  def validate_binary(kind, runner_id, value),
    do: {:error, {:invalid_selection_provider_value, runner_id, kind, value}}

  @doc "Rejects a competing legacy option that differs from the selected value."
  @spec reject_conflict(keyword(), String.t(), atom(), term()) :: :ok | {:error, term()}
  def reject_conflict(opts, runner_id, key, selected) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, ^selected} -> :ok
      {:ok, legacy} -> {:error, {:selection_option_conflict, runner_id, key, selected, legacy}}
    end
  end

  @doc "Rejects non-empty raw pass-through arguments."
  @spec reject_raw_arguments([term()], String.t()) :: :ok | {:error, term()}
  def reject_raw_arguments([], _runner_id), do: :ok

  def reject_raw_arguments(_args, runner_id),
    do: {:error, {:selection_raw_arguments_forbidden, runner_id}}

  defp permission_result(:ok), do: {:ok, nil}
  defp permission_result({:ok, derived}), do: {:ok, derived}
  defp permission_result({:error, _reason} = error), do: error
end
