defmodule Stateagent.Runner.Command do
  @moduledoc """
  Injectable command-execution boundary for external harness runners.

  Production adapters use `Stateagent.Runner.PortCommand`; tests can provide
  a small fake that yields recorded wire lines without starting a real CLI.
  """

  @type spec :: %{
          required(:executable) => String.t(),
          required(:args) => [String.t()],
          required(:session_id) => String.t(),
          optional(:cd) => String.t(),
          optional(:env) => [{String.t(), String.t()}],
          # Defaults to `:null`: a Port keeps its child's stdin pipe open for
          # the child's lifetime, which non-interactive CLIs wait on forever.
          optional(:stdin) => :null | :inherit,
          # One monotonic bound on the whole child run, mirroring
          # `Stateagent.Runner.CapabilityDiscovery.Process`. Absent or
          # non-positive means unbounded.
          optional(:turn_deadline_ms) => non_neg_integer(),
          # `event_id` of the `llm.request` that spawned this child, attached
          # to the durable `os.spawned` record.
          optional(:causation_id) => String.t()
        }

  @type result :: {:ok, non_neg_integer()} | {:error, term()}

  @callback run(spec(), (binary() -> any())) :: result()
end
