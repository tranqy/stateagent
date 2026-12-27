defmodule Stateagent.Test.SelectionNativeRunner do
  @moduledoc false

  @behaviour Stateagent.Runner

  alias Stateagent.Runner.Native

  @impl true
  def capabilities(opts) do
    if test_pid = Keyword.get(opts, :capability_test_pid) do
      send(test_pid, {:selection_capability_opts, opts})
    end

    {:ok, Keyword.fetch!(opts, :selection_capabilities)}
  end

  @impl true
  defdelegate first_turn(prompt, opts), to: Native

  @impl true
  defdelegate continue_turn(messages, prompt, opts), to: Native

  @impl true
  defdelegate recoverable?(reason), to: Native
end
