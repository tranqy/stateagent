defmodule Stateagent.Workspaces.Workspace do
  @moduledoc "A resolved, canonical working directory for one session."

  @enforce_keys [:session_id, :kind, :path]
  defstruct [:session_id, :kind, :path, :project_id]

  @type kind :: :project | :temporary
  @type t :: %__MODULE__{
          session_id: String.t(),
          kind: kind(),
          path: String.t(),
          project_id: integer() | nil
        }
end
