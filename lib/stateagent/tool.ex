defmodule Stateagent.Tool do
  @moduledoc """
  Behaviour for a tool the agent loop can call.

  Each tool is a module that describes itself (name, description, JSON-Schema
  parameters), declares its permission policy (`requires_approval?/0`), and
  executes (`run/2`). The known tools are listed in `Stateagent.Tools`;
  the loop discovers and dispatches them through that registry, never by
  hardcoding names.

  `run/2` receives the decoded input map (string keys, straight off the
  wire) and a `context` keyword list. The context currently carries:

    * `:session_id` — the emitting session (for tools that want it)
    * `:workspace` — the exact resolved session workspace; relative paths
      and shell commands use its path as their working directory
    * `:timeout` — override for tools with internal timeouts (bash)

  Tools always return text for the model:

    * `{:ok, string}` — result content
    * `{:error, string}` — failure content (sent back with `is_error: true`)

  The permission policy is data on the tool, not logic in the loop: when
  `requires_approval?/0` is true, the loop emits a `permission.check` event
  and blocks the call until the gate decides (see `Stateagent.Agent.Session`).

  ## Graceful cancel (optional)

  `run/2` executes in a BEAM task that the Session can brutal-kill at any
  time — which reaches only BEAM processes. A tool that does OS-level work
  (spawns processes, opens ports) should register a
  `Stateagent.Cancel.Handle` under the context's `:session_id` while that
  work is live, so `Session.cancel/1` can signal it gracefully before the
  brutal kill and reap it within a bounded grace afterwards (see
  `Stateagent.Cancel` for the sequence and `Stateagent.Tools.Bash` for the
  implementation). This is a convention, not a callback: the Session
  discovers live handles through the cancel registry, because it cannot
  know which tool a turn task is currently executing. Tools without a
  handle keep today's brutal-kill-only behavior; Phase 4 runner adapters
  register handles the same way (close the Port / SIGTERM its child).
  """

  @doc "The wire name of the tool (e.g. `\"read_file\"`)."
  @callback name() :: String.t()

  @doc "Human/model-facing description of what the tool does."
  @callback description() :: String.t()

  @doc "JSON-Schema map describing the tool's input object."
  @callback parameters() :: map()

  @doc "Whether an operator must approve each call before it executes."
  @callback requires_approval?() :: boolean()

  @doc "Executes the tool. Must not raise for bad input; return `{:error, text}`."
  @callback run(input :: map(), context :: keyword()) ::
              {:ok, String.t()} | {:error, String.t()}
end
