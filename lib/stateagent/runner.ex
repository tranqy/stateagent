defmodule Stateagent.Runner do
  @moduledoc """
  Contract between the Stateagent harness and an agent runtime.

  A runner owns model reasoning, its model/provider dialect, tool-call
  interpretation, continuation history, and runner-specific wire events. The
  harness owns process supervision, session lifecycle, approval registration
  and decisions, cancellation policy, persistence, and presentation.

  `capabilities/1` returns the provider-neutral model and permission metadata
  defined by `Stateagent.Runner.Capabilities`; exact provider values remain
  opaque until a validated selection returns to the owning adapter. Built-in
  discovery accepts a prior snapshot as `:previous_capabilities`; a failed
  refresh retains that snapshot as stale rather than presenting old values as
  launchable. `Source.observed_at` records when a fresh probe or fallback was
  evaluated.

  The turn callbacks return an opaque `runner_state`; the harness stores it but
  never inspects or modifies it. This keeps provider message formats and resume
  handles inside their runner. Runners communicate observable work through the event spine;
  they must not emit the harness-owned event types listed by
  `harness_event_types/0`.

  The harness passes `:causation_id`, `:correlation_id`, and `:runner_id` in
  each turn's options. A runner treats its continuation state as opaque while
  carrying those identifiers through every event it emits, so native and
  external runtimes share one provenance and causal model without exposing
  provider-specific state to the harness.
  """

  @type runner_state :: term()
  @type turn_result :: %{
          required(:session_id) => String.t(),
          required(:runner_state) => runner_state(),
          required(:final_text) => String.t(),
          required(:stop_reason) => term(),
          required(:turn) => pos_integer()
        }
  @type result ::
          {:ok, turn_result()}
          | {:error, term()}
          | {:error, term(), runner_state()}

  @type capabilities_result ::
          {:ok, Stateagent.Runner.Capabilities.t()}
          | {:error, term()}

  @callback capabilities(keyword()) :: capabilities_result()
  @callback first_turn(String.t(), keyword()) :: result()
  @callback continue_turn(runner_state(), String.t(), keyword()) :: result()
  @callback extend_turn(runner_state(), pos_integer(), keyword()) :: result()

  @doc """
  Whether the session can go on after a turn failed with this reason.

  A runner that emits an `error` event for a recoverable reason must end the turn
  after it with `turn.completed` or `turn.paused`. An `error` that is not about a
  single tool call puts the session in the `:error` state, and only a turn
  boundary clears it. Without one, a session that is still alive looks failed and
  accepts no further message.
  """
  @callback recoverable?(term()) :: boolean()

  @doc """
  Declares the delegation capability snapshot this runner exposes to children.

  Runners that support delegation implement this to return their current
  provider-neutral snapshot; runners that do not are treated as delegating no
  capabilities. The harness never branches on a runner module identity.
  """
  @callback delegation_capabilities(keyword()) ::
              {:ok, Stateagent.Delegation.CapabilitySnapshot.t()} | {:error, term()}

  @optional_callbacks extend_turn: 3, delegation_capabilities: 1

  @runner_event_types ~w(turn.started turn.paused llm.request llm.token llm.response tool.call tool.result runner.raw turn.completed context.integration.started context.integration.request context.integration.response context.integration.completed context.integration.failed context.integration.judge error)
  @harness_event_types ~w(session.started session.ended turn.extended workspace.resolved workspace.failed selection.requested selection.capabilities selection.validated selection.resolved selection.confirmation selection.rejected context.strategy.selected context.strategy.rejected message.user permission.check)

  @doc "Event types owned by runners as part of executing a turn."
  def runner_event_types, do: @runner_event_types

  @doc "Event types reserved for harness lifecycle and policy decisions."
  def harness_event_types, do: @harness_event_types

  @doc "Returns the architectural owner of a normalized event type."
  def owner(event_type) when event_type in @runner_event_types, do: :runner
  def owner(event_type) when event_type in @harness_event_types, do: :harness
  def owner(_event_type), do: :unknown
end
