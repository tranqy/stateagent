defmodule Stateagent.Delegation.AskFirstTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{CapabilityProfile, Events, HarnessIdentity, Preference}
  alias Stateagent.Events, as: EventSpine
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  test "an eligible recorded choice is approved and launched exactly once with one causal chain" do
    {session, id, context} = pending()

    assert {:ok, encoded} =
             Delegation.run(
               %{
                 "action" => "decide",
                 "delegation_id" => id,
                 "decision" => "approve",
                 "harness_id" => "stub",
                 "model_id" => "claude/stub"
               },
               context
             )

    # The launch reply reflects the child's state at reply time: a fast
    # stub turn can already be completed.
    assert Jason.decode!(encoded)["status"] in ["running", "completed"]
    assert_receive {:delegation_stub_started, _pid, "ask first", _workspace}

    events = EventSpine.list_session(session)
    decided = Enum.find(events, &(&1.type == "delegation.user_decided"))
    launched = Enum.find(events, &(&1.type == "delegation.launched"))
    selected = Enum.find(events, &(&1.type == "delegation.selected"))
    assert decided.causation_id == selected.event_id
    assert launched.causation_id == decided.event_id
    assert decided.correlation_id == selected.correlation_id

    assert decided.payload["decision"]["selection"] == %{
             "harness_id" => "stub",
             "model_id" => "claude/stub"
           }

    assert {:error, duplicate} =
             Delegation.run(
               %{
                 "action" => "decide",
                 "delegation_id" => id,
                 "decision" => "approve",
                 "harness_id" => "stub",
                 "model_id" => "claude/stub"
               },
               context
             )

    assert Jason.decode!(duplicate)["detail"] == "already_decided"
    assert Enum.count(EventSpine.list_session(session), &(&1.type == "delegation.launched")) == 1
  end

  test "reject is terminal without launch and survives a fold/reload" do
    {session, id, context} = pending()
    assert {:ok, encoded} = decision(context, id, "reject")
    assert Jason.decode!(encoded)["status"] == "cancelled"

    node = Events.fold(EventSpine.list_session(session)).delegations[id]
    assert node.status == :cancelled
    assert node.decision["outcome"] == "rejected"
    refute Enum.any?(EventSpine.list_session(session), &(&1.type == "delegation.launched"))
  end

  test "invalid, excluded, stale, and duplicate decisions fail closed" do
    {_session, id, context} = pending()

    for input <- [
          %{"decision" => "approve", "harness_id" => "missing", "model_id" => nil},
          %{"decision" => "approve", "harness_id" => "blocked", "model_id" => nil}
        ] do
      assert {:error, encoded} =
               Delegation.run(
                 Map.merge(input, %{"action" => "decide", "delegation_id" => id}),
                 context
               )

      assert Jason.decode!(encoded)["code"] == "decision_rejected"
    end

    assert {:ok, _} = decision(context, id, "reject")
    assert {:error, duplicate} = decision(context, id, "reject")
    assert Jason.decode!(duplicate)["detail"] == "already_decided"

    assert {:error, stale} = decision(context, Ecto.UUID.generate(), "reject")
    assert Jason.decode!(stale)["detail"] == "not_found"
  end

  test "concurrent decisions serialize to one durable outcome" do
    {session, id, context} = pending()

    results =
      ["reject", "reject"]
      |> Task.async_stream(&decision(context, id, &1), timeout: :infinity)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 1

    assert Enum.count(EventSpine.list_session(session), &(&1.type == "delegation.user_decided")) ==
             1
  end

  defp pending do
    session = "ask-first-#{Ecto.UUID.generate()}"

    {:ok, preference} =
      Preference.new(scope: :session, scope_id: session, routing_mode: :ask_first)

    context = context(session, preference)
    assert {:ok, encoded} = Delegation.run(request(), context)
    id = Jason.decode!(encoded)["delegation_id"]
    assert Events.fold(EventSpine.list_session(session)).delegations[id].status == :selected
    {session, id, context}
  end

  defp decision(context, id, decision) do
    Delegation.run(
      %{"action" => "decide", "delegation_id" => id, "decision" => decision},
      context
    )
  end

  defp request do
    %{
      "objective" => "ask first",
      "context" => "repo",
      "constraints" => "bounded",
      "expected_output" => "result",
      "routing_requirements" => %{"hard" => %{"tools" => ["shell"]}}
    }
  end

  defp context(session, preference) do
    {:ok, stub_identity} = HarnessIdentity.new(id: "stub", kind: :external, label: "Stub")

    {:ok, blocked_identity} =
      HarnessIdentity.new(id: "blocked", kind: :external, label: "Blocked")

    {:ok, stub} =
      CapabilityProfile.new(identity: stub_identity, availability: :available, tools: [:shell])

    {:ok, blocked} =
      CapabilityProfile.new(
        identity: blocked_identity,
        availability: :unavailable,
        tools: [:shell]
      )

    [
      session_id: session,
      delegation_profiles: [stub, blocked],
      delegation_models: %{"stub" => ["claude/stub"]},
      delegation_preferences: [preference],
      delegation_runner_lookup: fn
        "stub" -> {:ok, DelegationStubRunner}
        _ -> :error
      end,
      test_pid: self()
    ]
  end
end
