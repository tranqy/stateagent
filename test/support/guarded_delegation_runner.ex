defmodule Stateagent.Test.GuardedDelegationRunner do
  @moduledoc """
  `DelegationStubRunner` behind a permission mode that the real admission check
  refuses to start without an acknowledgement.

  Set the `:guarded_delegation_mode` application env to a keyword list of mode
  attributes to change what the mode allows, and with it the fingerprint.
  """
  @behaviour Stateagent.Runner

  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Test.DelegationStubRunner

  @impl true
  def capabilities(opts) do
    {:ok, base} = DelegationStubRunner.capabilities(opts)

    attrs =
      [
        id: "stub/guarded",
        label: "Guarded",
        description: "Runs commands without asking",
        provider_value: :guarded,
        filesystem: :workspace_write,
        commands: :allowed,
        network: :prompt,
        confirmation: :required
      ]
      |> Keyword.merge(Application.get_env(:stateagent, :guarded_delegation_mode, []))

    {:ok, mode} = PermissionMode.new(attrs)

    Capabilities.new(
      runner_id: base.runner_id,
      provider_id: base.provider_id,
      availability: base.availability,
      source: base.source,
      models: base.models,
      permission_modes: [mode],
      metadata: base.metadata
    )
  end

  @impl true
  defdelegate first_turn(prompt, opts), to: DelegationStubRunner

  @impl true
  defdelegate continue_turn(state, message, opts), to: DelegationStubRunner

  @impl true
  defdelegate recoverable?(reason), to: DelegationStubRunner
end
