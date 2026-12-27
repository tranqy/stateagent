defmodule Stateagent.Tools do
  @moduledoc """
  The tool registry: the list of `Stateagent.Tool` modules the agent loop
  can call, plus name-based lookup and dispatch.

  `definitions/0` returns provider-neutral tool schemas (string-keyed maps
  with `"name"`, `"description"`, `"input_schema"`) — the exact shape the
  loop wraps into the wire format of whatever provider it speaks.
  """

  @modules [
    Stateagent.Tools.ReadFile,
    Stateagent.Tools.ListDir,
    Stateagent.Tools.SessionHistory,
    Stateagent.Tools.Checkpoint,
    Stateagent.Tools.Bash,
    Stateagent.Tools.Delegation
  ]

  @doc "The registered tool modules, in definition order."
  @spec modules() :: [module()]
  def modules, do: @modules ++ Application.get_env(:stateagent, :extra_tools, [])

  @doc "Looks a tool module up by its wire name."
  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(name) do
    case Enum.find(modules(), fn module -> name in tool_names(module) end) do
      nil -> :error
      module -> {:ok, module}
    end
  end

  @doc """
  Provider-neutral tool schemas (string-keyed maps with `input_schema`),
  leaving out the tools named in `exclude`.
  """
  @spec definitions([String.t()]) :: [map()]
  def definitions(exclude \\ []) do
    modules()
    |> Enum.flat_map(fn module ->
      Code.ensure_loaded!(module)

      if function_exported?(module, :definitions, 0),
        do: module.definitions(),
        else: [
          %{
            "name" => module.name(),
            "description" => module.description(),
            "input_schema" => module.parameters()
          }
        ]
    end)
    |> Enum.reject(&(&1["name"] in exclude))
  end

  @doc "The known tool names, leaving out those in `exclude`."
  @spec names([String.t()]) :: [String.t()]
  def names(exclude \\ []),
    do: modules() |> Enum.flat_map(&tool_names/1) |> Enum.reject(&(&1 in exclude))

  defp tool_names(module) do
    Code.ensure_loaded!(module)

    if function_exported?(module, :definitions, 0),
      do: Enum.map(module.definitions(), & &1["name"]),
      else: [module.name()]
  end

  @doc """
  Whether a tool call must pass the permission gate before executing.
  Unknown names are conservatively treated as requiring approval.
  """
  @spec requires_approval?(String.t()) :: boolean()
  def requires_approval?(name) do
    case fetch(name) do
      {:ok, module} -> module.requires_approval?()
      :error -> true
    end
  end

  @doc "Runs a known tool by name. See `c:Stateagent.Tool.run/2`."
  @spec run(String.t(), map(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run(name, input, context \\ []) do
    case fetch(name) do
      {:ok, module} -> module.run(input, context)
      :error -> {:error, "Unknown tool: #{name}"}
    end
  end
end
