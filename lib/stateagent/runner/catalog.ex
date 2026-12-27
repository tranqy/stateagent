defmodule Stateagent.Runner.Catalog do
  @moduledoc """
  Stable, user-facing catalog of runners available to the Stateagent harness.

  Provider protocol details intentionally live below each runner in
  `Stateagent.Runner.Provider` implementations. This module only maps durable
  UI/API identifiers to runner modules; it never interprets provider wire data.
  """

  @runners [
    {"native", "Native", Stateagent.Runner.Native},
    {"claude", "Claude Code", Stateagent.Runner.Claude},
    {"codex", "Codex", Stateagent.Runner.Codex},
    {"opencode", "OpenCode", Stateagent.Runner.OpenCode}
  ]

  @doc "Runner choices as `{label, id}` pairs for forms."
  def options, do: Enum.map(@runners, fn {id, label, _module} -> {label, id} end)

  @doc """
  The default runner module for new sessions.

  Reads `config :stateagent, :default_runner` (a durable catalog id) and falls
  back to the first catalog entry when unset or unknown.
  """
  @spec default() :: module()
  def default do
    id = Application.get_env(:stateagent, :default_runner, default_id())
    default_runner(id)
  end

  defp default_runner(id) when is_binary(id) do
    case fetch(id) do
      {:ok, module} -> module
      :error -> default_runner(default_id())
    end
  end

  defp default_runner(_id), do: default_runner(default_id())

  defp default_id, do: @runners |> hd() |> elem(0)

  @doc "Stable runner records used by capability consumers and contract tests."
  def entries do
    Enum.map(@runners, fn {id, label, module} -> %{id: id, label: label, module: module} end)
  end

  @doc "Resolves a public runner id without converting user input to atoms."
  @spec fetch(binary()) :: {:ok, module()} | :error
  def fetch(id) when is_binary(id) do
    case Enum.find(@runners, fn {candidate, _label, _module} -> candidate == id end) do
      {_id, _label, module} -> {:ok, module}
      nil -> :error
    end
  end

  @doc "Loads a runner's provider-neutral capability snapshot."
  @spec capabilities(binary(), keyword()) ::
          {:ok, Stateagent.Runner.Capabilities.t()} | {:error, term()}
  def capabilities(id, opts \\ []) when is_binary(id) do
    with {:ok, runner} <- fetch(id),
         {:ok, %Stateagent.Runner.Capabilities{runner_id: ^id} = capabilities} <-
           runner.capabilities(opts) do
      {:ok, capabilities}
    else
      :error ->
        {:error, :unknown_runner}

      {:ok, %Stateagent.Runner.Capabilities{runner_id: other}} ->
        {:error, {:runner_id_mismatch, id, other}}

      {:ok, other} ->
        {:error, {:invalid_capabilities, other}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Returns the durable id for a runner module."
  def id(module) do
    case public_id(module) do
      {:ok, id} -> id
      :error -> inspect(module)
    end
  end

  @doc "Returns the durable catalog id for a built-in runner module."
  @spec public_id(module()) :: {:ok, String.t()} | :error
  def public_id(module) do
    case Enum.find(@runners, fn {_id, _label, candidate} -> candidate == module end) do
      {id, _label, _module} -> {:ok, id}
      nil -> :error
    end
  end
end
