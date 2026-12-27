defmodule Stateagent.Workspaces.Error do
  @moduledoc "A structured workspace-resolution failure suitable for callers and events."

  @enforce_keys [:code, :message]
  defstruct [:code, :message, details: %{}]

  @type t :: %__MODULE__{code: atom(), message: String.t(), details: map()}
end
