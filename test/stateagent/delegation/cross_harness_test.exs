defmodule Stateagent.Delegation.CrossHarnessTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{CapabilityProfile, Events, HarnessIdentity, Lifecycle, Preference}
  alias Stateagent.Projects
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  @harnesses ~w(claude codex opencode)

  setup do
    root = Path.join(System.tmp_dir!(), "delegation-cross-harness-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, project} = Projects.create_project(%{name: "Delegation matrix", folder_path: root})
    on_exit(fn -> File.rm_rf!(root) end)
    %{project: project}
  end

  test "native delegation dispatches each supported external harness through one stub boundary",
       %{
         project: project
       } do
    for harness <- @harnesses do
      session = "cross-harness-#{harness}-#{Ecto.UUID.generate()}"

      assert {:ok, encoded} =
               Delegation.run(
                 request("dispatch:#{harness}", harness, "#{harness}/stub"),
                 context(session, project)
               )

      decoded = Jason.decode!(encoded)
      assert %{"ok" => true} = decoded
      # The reply reflects the child's state at reply time; the fast stub
      # turn may already be completed.
      assert decoded["child"]["status"] in ["running", "completed"]

      assert_receive {:delegation_stub_prompt, prompt}

      assert prompt ==
               "## Objective\n\ndispatch:#{harness}\n\n## Context\n\nrepository\n\n" <>
                 "## Constraints\n\nbounded and read-only\n\n" <>
                 "## Expected output\n\nstructured result"

      assert_receive {:delegation_stub_started, _pid, "dispatch:" <> ^harness, workspace}
      assert workspace.path == project.folder_path

      assert_receive {:delegation_stub_capabilities, inherited_harnesses, inherited_models}
      assert Enum.sort(inherited_harnesses) == Enum.sort(@harnesses)
      assert Map.keys(inherited_models) |> Enum.sort() == Enum.sort(@harnesses)

      assert_eventually(session, fn node -> node.status == :completed end)
      node = only_node(session)
      assert node.selection["effective"]["harness_id"] == harness
      assert node.selection["effective"]["model_id"] == "#{harness}/stub"

      assert List.last(node.lifecycle)["result"]["final_text"] ==
               "stub result: dispatch:#{harness}"
    end
  end

  test "automatic, ask-first, forced, preferred, avoided, and disallowed routing is deterministic" do
    cases = [
      {"automatic", [], :ask_first, nil},
      {"ask-first", [preference(:session, :ask_first)], :ask_first, nil},
      {"forced", [preference(:dispatch, :automatic, forced: %{"codex" => []})], :selected,
       "codex"},
      {"preferred", [preference(:dispatch, :automatic, preferred: %{"opencode" => []})],
       :selected, "opencode"},
      {"avoided", [preference(:dispatch, :automatic, avoided: %{"claude" => []})], :ask_first,
       nil},
      {"disallowed", [preference(:dispatch, :automatic, disallowed: %{"codex" => []})],
       :ask_first, nil}
    ]

    for {label, preferences, outcome, selected} <- cases do
      session = "routing-#{label}-#{Ecto.UUID.generate()}"
      assert {:ok, encoded} = Delegation.run(request(label), context(session, nil, preferences))
      routing = Jason.decode!(encoded)["routing"]
      assert routing["outcome"] == Atom.to_string(outcome)
      assert get_in(routing, ["selection", "harness_id"]) == selected

      if label == "disallowed" do
        candidate = Enum.find(routing["candidates"], &(&1["harness_id"] == "codex"))
        refute candidate["eligible?"]
        assert "disallowed" in candidate["exclusion_reasons"]
      end
    end
  end

  test "hard prohibitions beat narrower force and invalid explicit models fail closed" do
    assert {:error, {:contradictory_preference, :forced_disallowed, ["claude"]}} =
             Preference.new(
               scope: :dispatch,
               scope_id: "dispatch",
               forced: %{"claude" => []},
               disallowed: %{"claude" => []}
             )

    session = "invalid-model-#{Ecto.UUID.generate()}"

    assert {:error, encoded} =
             Delegation.run(request("invalid", "claude", "claude/not-present"), context(session))

    assert Jason.decode!(encoded)["code"] == "routing_failure"
    assert Stateagent.Events.list_session(session) == []
  end

  test "unavailable, stale, and unknown candidates are excluded without launch" do
    profiles = [
      profile("claude", :unavailable),
      profile("codex", :stale),
      profile("opencode", :unknown)
    ]

    session = "availability-#{Ecto.UUID.generate()}"

    assert {:ok, encoded} =
             Delegation.run(request("availability"), context(session, nil, [], profiles))

    assert %{"routing" => %{"outcome" => "no_candidate", "candidates" => candidates}} =
             Jason.decode!(encoded)

    assert Enum.all?(candidates, &("unavailable" in &1["exclusion_reasons"]))
    refute Enum.any?(Stateagent.Events.list_session(session), &(&1.type == "delegation.launched"))
  end

  test "depth and budget limits stop before any delegation event" do
    for limits <- [
          %{depth: 1, max_depth: 1, max_budget: 2},
          %{depth: 0, max_depth: 1, max_budget: 1, tree_id: "exhausted-tree"}
        ] do
      session = "limit-#{Ecto.UUID.generate()}"
      ctx = Keyword.put(context(session), :delegation_limits, limits)

      if Map.get(limits, :tree_id) == "exhausted-tree" do
        assert {:ok, _} =
                 Lifecycle.reserve(
                   session,
                   "already-consumed",
                   limits,
                   [],
                   {[], System.monotonic_time()}
                 )
      end

      assert {:error, encoded} = Delegation.run(request("limited"), ctx)
      assert Jason.decode!(encoded)["code"] == "delegation_limit"
      assert Stateagent.Events.list_session(session) == []
    end
  end

  test "failure, cancellation, concurrent completion, continuation evidence, and restoration remain attributable",
       %{
         project: project
       } do
    failure_session = "failure-#{Ecto.UUID.generate()}"

    assert {:ok, _} =
             Delegation.run(
               request("fail:adapter", "claude", "claude/stub"),
               context(failure_session, project)
             )

    assert_receive {:delegation_stub_started, _pid, "fail:adapter", _workspace}
    assert_eventually(failure_session, &(&1.status == :failed))

    assert List.last(only_node(failure_session).lifecycle)["retry"] ==
             "explicit_new_delegation_required"

    cancel_session = "cancel-#{Ecto.UUID.generate()}"

    assert {:ok, cancel_encoded} =
             Delegation.run(
               request("hold:cancel", "codex", "codex/stub"),
               context(cancel_session, project)
             )

    cancel_id = Jason.decode!(cancel_encoded)["delegation_id"]
    assert_receive {:delegation_stub_started, _pid, "hold:cancel", _workspace}
    assert {:ok, %{status: :cancelled}} = Lifecycle.cancel(cancel_session, cancel_id)
    assert only_node(cancel_session).status == :cancelled

    sessions =
      for harness <- @harnesses, do: {harness, "concurrent-#{harness}-#{Ecto.UUID.generate()}"}

    Enum.each(sessions, fn {harness, session} ->
      assert {:ok, _} =
               Delegation.run(
                 request("dispatch:#{harness}", harness, "#{harness}/stub"),
                 context(session, project)
               )
    end)

    for _ <- sessions, do: assert_receive({:delegation_stub_started, _pid, _prompt, _workspace})

    Enum.each(sessions, fn {_harness, session} ->
      assert_eventually(session, &(&1.status == :completed))
    end)

    restored_session = sessions |> hd() |> elem(1)
    restored_id = only_node(restored_session).id
    :sys.replace_state(Lifecycle, fn state -> %{state | children: %{}} end)
    assert {:ok, restored} = Lifecycle.restore(restored_session)

    assert %{status: :completed} =
             Enum.find(restored, &(&1.session_id == "delegation-#{restored_id}"))

    {:ok, context} =
      Events.requested("continuation-#{Ecto.UUID.generate()}", %{delegation_id: "continued"})

    {:ok, _context} = Events.continued(context, %{child: %{session_id: "child"}, turn: 2})
    assert List.last(only_node(context.session_id).lifecycle)["turn"] == 2
  end

  defp request(objective, harness_id \\ nil, model_id \\ nil) do
    %{
      "objective" => objective,
      "context" => "repository",
      "constraints" => "bounded and read-only",
      "expected_output" => "structured result",
      "routing_requirements" => %{}
    }
    |> maybe_put("harness_id", harness_id)
    |> maybe_put("model_id", model_id)
  end

  defp context(session, project \\ nil, preferences \\ [], profiles \\ nil) do
    profiles = profiles || Enum.map(@harnesses, &profile(&1, :available))

    [
      session_id: session,
      workspace:
        project &&
          %Stateagent.Workspaces.Workspace{
            session_id: session,
            kind: :project,
            path: project.folder_path,
            project_id: project.id
          },
      test_pid: self(),
      delegation_profiles: profiles,
      delegation_preferences: preferences,
      delegation_models: Map.new(@harnesses, &{&1, ["#{&1}/stub"]}),
      delegation_runner_lookup: fn harness when harness in @harnesses ->
        {:ok, DelegationStubRunner}
      end
    ]
  end

  defp profile(id, availability) do
    {:ok, identity} = HarnessIdentity.new(id: id, kind: :external, label: String.capitalize(id))
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: availability)
    profile
  end

  defp preference(scope, mode, attrs \\ []) do
    {:ok, preference} =
      Preference.new(
        Keyword.merge([scope: scope, scope_id: Atom.to_string(scope), routing_mode: mode], attrs)
      )

    preference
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

  defp assert_eventually(session, predicate, attempts \\ 50)

  defp assert_eventually(_session, _predicate, 0),
    do: flunk("delegation did not reach expected state")

  defp assert_eventually(session, predicate, attempts) do
    node = only_node(session)

    if predicate.(node) do
      :ok
    else
      _ = :sys.get_state(Lifecycle)
      assert_eventually(session, predicate, attempts - 1)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
