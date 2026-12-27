defmodule Stateagent.Delegation.PermissionModeTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{CapabilityProfile, Events, HarnessIdentity, Preference}
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  @permission_mode_id "stub/guarded"

  test "direct selection carries an explicit runner-scoped permission mode into child launch" do
    session = session_id("direct")

    assert {:ok, encoded} =
             Delegation.run(request(@permission_mode_id), context(session, :automatic))

    assert %{
             "routing" => %{
               "outcome" => "selected",
               "selection" => %{"permission_mode_id" => @permission_mode_id}
             }
           } = Jason.decode!(encoded)

    assert_receive {:delegation_stub_started, _pid, "permission mode", _workspace}
    assert_receive {:delegation_stub_permission_mode, @permission_mode_id}

    wait_until_terminal(session)
    node = only_node(session)
    assert node.selection["effective"]["permission_mode_id"] == @permission_mode_id
    assert List.first(node.lifecycle)["child"]["permission_mode_id"] == @permission_mode_id
  end

  test "a required but omitted permission mode asks explicitly and does not launch" do
    session = session_id("missing")

    assert {:ok, encoded} = Delegation.run(request(nil), context(session, :automatic))
    routing = Jason.decode!(encoded)["routing"]

    assert routing["outcome"] == "ask_first"
    assert routing["rationale"]["code"] == "permission_mode_required"

    assert routing["rationale"]["choices"] == [
             %{
               "harness_id" => "stub",
               "model_id" => "claude/stub",
               "permission_mode_id" => @permission_mode_id
             }
           ]

    refute_receive {:delegation_stub_started, _, _, _}
  end

  test "invalid dispatch and ask-first permission modes fail closed" do
    invalid_session = session_id("invalid-dispatch")

    assert {:error, encoded} =
             Delegation.run(request("stub/not-present"), context(invalid_session, :automatic))

    assert Jason.decode!(encoded)["detail"] == ":unknown_permission_mode"
    assert Stateagent.Events.list_session(invalid_session) == []

    ask_session = session_id("invalid-decision")
    assert {:ok, pending} = Delegation.run(request(nil), context(ask_session, :ask_first))
    delegation_id = Jason.decode!(pending)["delegation_id"]

    assert {:error, rejected} =
             Delegation.run(
               %{
                 "action" => "decide",
                 "delegation_id" => delegation_id,
                 "decision" => "approve",
                 "harness_id" => "stub",
                 "model_id" => "claude/stub",
                 "permission_mode_id" => "stub/not-present"
               },
               context(ask_session, :ask_first)
             )

    assert Jason.decode!(rejected)["detail"] == "ineligible_selection"
    refute_receive {:delegation_stub_started, _, _, _}
  end

  test "ask-first approval preserves permission selection and event causality" do
    session = session_id("ask-first")
    ctx = context(session, :ask_first)
    assert {:ok, pending} = Delegation.run(request(nil), ctx)
    delegation_id = Jason.decode!(pending)["delegation_id"]

    assert {:ok, _approved} =
             Delegation.run(
               %{
                 "action" => "decide",
                 "delegation_id" => delegation_id,
                 "decision" => "approve",
                 "harness_id" => "stub",
                 "model_id" => "claude/stub",
                 "permission_mode_id" => @permission_mode_id
               },
               ctx
             )

    assert_receive {:delegation_stub_started, _pid, "permission mode", _workspace}
    assert_receive {:delegation_stub_permission_mode, @permission_mode_id}

    wait_until_terminal(session)

    events = Stateagent.Events.list_session(session)
    selected = Enum.find(events, &(&1.type == "delegation.selected"))
    decided = Enum.find(events, &(&1.type == "delegation.user_decided"))
    launched = Enum.find(events, &(&1.type == "delegation.launched"))

    assert decided.causation_id == selected.event_id
    assert launched.causation_id == decided.event_id

    assert decided.payload["decision"]["selection"]["permission_mode_id"] ==
             @permission_mode_id
  end

  defp request(permission_mode_id) do
    %{
      "objective" => "permission mode",
      "context" => "repository",
      "constraints" => "bounded",
      "expected_output" => "result",
      "harness_id" => "stub",
      "model_id" => "claude/stub"
    }
    |> maybe_put("permission_mode_id", permission_mode_id)
  end

  defp context(session, routing_mode) do
    {:ok, identity} = HarnessIdentity.new(id: "stub", kind: :external, label: "Stub")

    {:ok, profile} =
      CapabilityProfile.new(
        identity: identity,
        availability: :available,
        permissions: %{
          modes: [
            %{
              id: @permission_mode_id,
              label: "Guarded",
              description: "Stubbed permission boundary"
            }
          ]
        }
      )

    {:ok, preference} =
      Preference.new(scope: :session, scope_id: session, routing_mode: routing_mode)

    [
      session_id: session,
      delegation_profiles: [profile],
      delegation_models: %{"stub" => ["claude/stub"]},
      delegation_preferences: [preference],
      delegation_runner_lookup: fn "stub" -> {:ok, DelegationStubRunner} end,
      test_pid: self()
    ]
  end

  defp only_node(session) do
    [node] =
      session
      |> Stateagent.Events.list_session()
      |> Events.fold()
      |> Map.fetch!(:delegations)
      |> Map.values()

    node
  end

  defp session_id(label), do: "permission-mode-#{label}-#{Ecto.UUID.generate()}"

  defp wait_until_terminal(session, attempts \\ 50)
  defp wait_until_terminal(_session, 0), do: flunk("delegated child did not finish")

  defp wait_until_terminal(session, attempts) do
    if only_node(session).status in [:completed, :failed] do
      :ok
    else
      _ = :sys.get_state(Stateagent.Delegation.Lifecycle)
      wait_until_terminal(session, attempts - 1)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
