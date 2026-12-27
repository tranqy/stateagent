defmodule Stateagent.Runner.Native.ContextContinuation do
  @moduledoc "Summary-context metadata around a native loop continuation."

  @enforce_keys [:loop, :state, :prefix_length, :first_turn]
  defstruct [:loop, :state, :prefix_length, :first_turn]
end
