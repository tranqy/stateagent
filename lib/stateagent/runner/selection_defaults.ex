defmodule Stateagent.Runner.SelectionDefaults do
  @moduledoc """
  Persistence boundary for harness and runner selection defaults.

  Only runner-scoped public ids are stored. Capability validation deliberately
  happens when a session resolves a selection, so a temporarily unavailable
  runner never causes its requested policy to be rewritten or discarded.
  """

  alias Stateagent.Repo
  alias Stateagent.Runner.SelectionDefault

  @doc "Returns the harness baseline for a runner, if configured."
  @spec get_harness_default(String.t()) :: SelectionDefault.t() | nil
  def get_harness_default(runner_id), do: get(:harness, runner_id)

  @doc "Returns the runner-specific default, if configured."
  @spec get_runner_default(String.t()) :: SelectionDefault.t() | nil
  def get_runner_default(runner_id), do: get(:runner, runner_id)

  @doc "Persists or updates the harness baseline for a runner."
  @spec put_harness_default(String.t(), map() | keyword()) ::
          {:ok, SelectionDefault.t()} | {:error, Ecto.Changeset.t()}
  def put_harness_default(runner_id, attrs), do: put(:harness, runner_id, attrs)

  @doc "Persists or updates the runner-specific default."
  @spec put_runner_default(String.t(), map() | keyword()) ::
          {:ok, SelectionDefault.t()} | {:error, Ecto.Changeset.t()}
  def put_runner_default(runner_id, attrs), do: put(:runner, runner_id, attrs)

  defp get(scope, runner_id) when scope in [:harness, :runner] and is_binary(runner_id) do
    Repo.get_by(SelectionDefault, scope: Atom.to_string(scope), runner_id: runner_id)
  end

  defp put(scope, runner_id, attrs) when scope in [:harness, :runner] do
    attrs =
      attrs
      |> Map.new()
      |> normalize_attrs()
      |> Map.put(:scope, Atom.to_string(scope))
      |> Map.put(:runner_id, runner_id)

    default = get(scope, runner_id) || %SelectionDefault{}

    default
    |> SelectionDefault.changeset(attrs)
    |> Repo.insert_or_update()
  end

  defp normalize_attrs(attrs) do
    Enum.reduce([:model_id, :permission_mode_id], %{}, fn key, normalized ->
      cond do
        Map.has_key?(attrs, key) ->
          Map.put(normalized, key, Map.fetch!(attrs, key))

        Map.has_key?(attrs, Atom.to_string(key)) ->
          Map.put(normalized, key, Map.fetch!(attrs, Atom.to_string(key)))

        true ->
          normalized
      end
    end)
  end
end
