defmodule Stateagent.Cancel.Handle do
  @moduledoc """
  One graceful-cancel handle: everything `Stateagent.Cancel` needs to stop
  a piece of OS-level work a tool or runner holds (a shell process tree
  today; a Port adapter's child process in Phase 4).

  A handle is three funs around an opaque token:

    * `:stop` — 0-arity. Signals the work to stop GRACEFULLY (SIGTERM the
      process tree; a Port adapter would close the port / SIGTERM its
      child) and returns a token the other two funs understand (for
      `Stateagent.ProcessTree`-backed handles, the captured processes with
      their start times). Called once per cancel, but a tree
      can be signalled through two handles: must tolerate a repeat.
      Must be fast and non-blocking — the Session bounds the waiting, not
      the handle — and must snapshot whatever it needs while its root is
      still alive (see `Stateagent.ProcessTree` on re-parenting).
    * `:alive?` — 1-arity, `(token -> boolean)`. True while the graceful
      stop has not taken effect yet. Polled by the dispatcher during the
      grace window, so it must be cheap.
    * `:kill` — 1-arity, `(token -> :ok)`. The escalation: forceful stop
      (SIGKILL) for whatever the grace window did not collect. Must check
      again that it still hits the same work: pids are reused.

  All three must tolerate already-dead targets without raising; the
  dispatcher defends against exceptions anyway (`Stateagent.Cancel` never
  lets a handle derail a cancel), but a handle that raises simply forfeits
  its escalation.
  """

  @enforce_keys [:label, :stop, :alive?, :kill]
  defstruct [:label, :stop, :alive?, :kill]

  @type t :: %__MODULE__{
          label: String.t(),
          stop: (-> token :: term()),
          alive?: (token :: term() -> boolean()),
          kill: (token :: term() -> :ok)
        }
end
