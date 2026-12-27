defmodule Stateagent.DelegationHelpers do
  @moduledoc "Drives the delegation tool against stub runners and reads the result back."

  import ExUnit.Assertions

  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity, Lifecycle}
  alias Stateagent.Delegation.Events, as: DelegationEvents
  alias Stateagent.Events
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  def unique(prefix), do: "#{prefix}-#{Ecto.UUID.generate()}"

  def request(objective) do
    %{
      "objective" => objective,
      "context" => "the repository",
      "constraints" => "read-only",
      "expected_output" => "a short report",
      "harness_id" => "claude",
      "model_id" => "claude/stub",
      "routing_requirements" => %{}
    }
  end

  def context(parent, opts \\ []) do
    {:ok, identity} = HarnessIdentity.new(id: "claude", kind: :external, label: "Claude")
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: :available)

    Keyword.merge(
      [
        session_id: parent,
        test_pid: self(),
        delegation_profiles: [profile],
        delegation_models: %{"claude" => ["claude/stub"]},
        delegation_runner_lookup: fn "claude" -> {:ok, DelegationStubRunner} end
      ],
      opts
    )
  end

  def run(input, context) do
    {tag, encoded} = Delegation.run(input, context)
    {tag, Jason.decode!(encoded)}
  end

  @doc "Dispatches `objective` and returns its delegation id and decoded reply."
  def dispatch!(objective, context) do
    assert {:ok, reply} = run(request(objective), context)
    {reply["delegation_id"], reply}
  end

  def node(parent, id), do: DelegationEvents.fold(Events.list_session(parent)).delegations[id]

  def count(session, type), do: Enum.count(Events.list_session(session), &(&1.type == type))

  @doc "Waits for the delegation to settle, using the parent's own event topic."
  def await_status(parent, id, status) do
    Events.subscribe_session(parent)
    wait_for_status(parent, id, status)
    Events.unsubscribe_session(parent)
    node(parent, id)
  end

  defp wait_for_status(parent, id, status) do
    case node(parent, id) do
      %{status: ^status} ->
        :ok

      %{status: current} ->
        assert_receive {:stateagent_event, %{type: "delegation." <> _rest}},
                       5_000,
                       "delegation stayed #{current}, expected #{status}"

        wait_for_status(parent, id, status)
    end
  end

  @doc "Lets a child finish its turn and closes it, so nothing writes after the test."
  def close_child(id) do
    child = "delegation-" <> id
    _ = Stateagent.Agent.await_idle(child, 5_000)
    _ = Stateagent.Agent.close(child)
    _ = :sys.get_state(Lifecycle)
    :ok
  end

  @doc "Drops everything the lifecycle holds in memory, as a restart would."
  def forget_lifecycle do
    :sys.replace_state(Lifecycle, &%{&1 | children: %{}, budgets: %{}, launches: %{}})
    :ok
  end
end
