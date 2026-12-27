defmodule Stateagent.Tools.DelegationTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity, Preference, Preferences}
  alias Stateagent.Events
  alias Stateagent.Tools.Delegation

  @session "delegation-tool-test"

  test "exposes a provider-neutral delegation schema" do
    [definition | rest] = Delegation.definitions()
    assert definition["name"] == "delegate"

    assert Enum.map(rest, & &1["name"]) ==
             ~w(delegation_decide delegation_status delegation_cancel delegation_result)

    assert definition["input_schema"]["required"] ==
             ~w(objective context constraints expected_output)

    assert Stateagent.Tools.requires_approval?("delegate")
  end

  test "records automatic routing intent without launching a child" do
    assert {:ok, output} = Delegation.run(request(), context())

    assert %{"ok" => true, "lifecycle" => "pending", "delegation_id" => id} =
             Jason.decode!(output)

    assert Enum.map(Events.list_session(@session), & &1.type) == [
             "delegation.requested",
             "delegation.candidate_evaluated",
             "delegation.selected"
           ]

    assert {:ok, status} =
             Delegation.run(%{"action" => "status", "delegation_id" => id}, context())

    assert Jason.decode!(status)["status"] == "selected"
  end

  test "native dispatch consumes durable policy and records deterministic provenance" do
    assert {:ok, global} =
             Preference.new(scope: :global, routing_mode: :ask_first, preferred: %{"stub" => []})

    assert {:ok, ^global} = Preferences.put(global)

    assert {:ok, project} =
             Preference.new(scope: :project, scope_id: "42", preferred: %{"stub" => []})

    assert {:ok, ^project} = Preferences.put(project)

    workspace = %Stateagent.Workspaces.Workspace{
      session_id: @session,
      kind: :project,
      path: System.tmp_dir!(),
      project_id: 42
    }

    assert {:ok, output} =
             Delegation.run(request(), Keyword.put(context(), :workspace, workspace))

    assert Jason.decode!(output)["routing"]["outcome"] == "ask_first"

    [requested, _candidate, selected] = Events.list_session(@session)
    source = requested.payload["policy_source"]
    assert source["kind"] == "effective_delegation_policy"
    assert source["fingerprint"] =~ ~r/^[0-9a-f]{64}$/
    assert Enum.map(source["sources"], & &1["scope"]) == ["global", "project"]
    assert selected.payload["policy_source"] == source
  end

  test "native dispatch loads persona-scoped policy from the loop context" do
    assert {:ok, persona} =
             Preference.new(
               scope: :persona,
               scope_id: "17",
               routing_mode: :ask_first,
               preferred: %{"stub" => []}
             )

    assert {:ok, ^persona} = Preferences.put(persona)

    persona_snapshot = %{
      "schema_version" => 1,
      "id" => 17,
      "name" => "Coordinator",
      "description" => nil,
      "prompt" => "Coordinate bounded work.",
      "composition" => "layer",
      "tool_allowlist" => [],
      "permission_mode_id" => nil
    }

    assert {:ok, output} =
             Delegation.run(
               request(),
               Keyword.put(context(), :persona_snapshot, persona_snapshot)
             )

    assert Jason.decode!(output)["routing"]["outcome"] == "ask_first"

    [requested | _] = Events.list_session(@session)
    assert Enum.map(requested.payload["policy_source"]["sources"], & &1["scope"]) == ["persona"]
  end

  test "returns normal invalid requirement and depth-limit results" do
    assert {:error, invalid} =
             Delegation.run(
               Map.put(request(), "routing_requirements", %{"nope" => true}),
               context()
             )

    assert Jason.decode!(invalid)["code"] == "invalid_requirements"

    assert {:error, limited} =
             Delegation.run(
               request(),
               Keyword.put(context(), :delegation_limits, %{depth: 1, max_depth: 1})
             )

    assert Jason.decode!(limited)["code"] == "delegation_limit"
  end

  test "dispatch schema exposes optional budget/depth narrowing fields" do
    [definition | _] = Delegation.definitions()
    schema = definition["input_schema"]

    assert schema["properties"]["max_budget"] == %{
             "type" => "integer",
             "minimum" => 1,
             "description" => description_for("max_budget")
           }

    assert schema["properties"]["max_depth"] == %{
             "type" => "integer",
             "minimum" => 0,
             "description" => description_for("max_depth")
           }

    refute "max_budget" in schema["required"]
    refute "max_depth" in schema["required"]
    assert Stateagent.Tools.requires_approval?("delegate")
  end

  test "narrowing at or below the ceiling is emitted in the reservation limits" do
    limits = %{tree_id: "narrow-tree", depth: 0, max_depth: 2, max_budget: 4}
    narrowed = Map.merge(request(), %{"max_budget" => 2, "max_depth" => 1})

    assert {:ok, output} =
             Delegation.run(narrowed, Keyword.put(context(), :delegation_limits, limits))

    assert %{"ok" => true, "delegation_id" => id} = Jason.decode!(output)

    [requested | _] = Events.list_session(@session)

    assert requested.type == "delegation.requested"

    assert requested.payload["limits"] == %{
             "tree_id" => "narrow-tree",
             "depth" => 0,
             "max_depth" => 1,
             "max_budget" => 2,
             "parent_delegation_id" => nil
           }

    fold = Stateagent.Delegation.Events.fold(Events.list_session(@session))
    assert fold.delegations[id].limits == requested.payload["limits"]
  end

  test "narrowing above the ceiling is rejected before any delegation event" do
    limits = %{tree_id: "ceiling-tree", depth: 0, max_depth: 1, max_budget: 2}

    for over <- [
          %{"max_budget" => 3},
          %{"max_depth" => 2},
          %{"max_budget" => 3, "max_depth" => 2}
        ] do
      session = "above-ceiling-#{Ecto.UUID.generate()}"

      assert {:error, encoded} =
               Delegation.run(
                 Map.merge(request(), over),
                 session_id: session,
                 delegation_limits: limits
               )

      assert %{"ok" => false, "code" => "delegation_limit"} = Jason.decode!(encoded)
      assert Events.list_session(session) == []
    end
  end

  test "narrowing is bounded by the default ceiling when no limits are configured" do
    assert {:error, encoded} = Delegation.run(Map.put(request(), "max_budget", 2), context())
    assert Jason.decode!(encoded)["code"] == "delegation_limit"

    assert {:error, encoded} = Delegation.run(Map.put(request(), "max_depth", 2), context())
    assert Jason.decode!(encoded)["code"] == "delegation_limit"
  end

  test "malformed budget or depth fields are invalid input" do
    for malformed <- [
          %{"max_budget" => "3"},
          %{"max_budget" => 0},
          %{"max_depth" => -1},
          %{"max_depth" => 1.5}
        ] do
      assert {:error, encoded} = Delegation.run(Map.merge(request(), malformed), context())
      assert Jason.decode!(encoded)["code"] == "invalid_input"
      assert Events.list_session(@session) == []
    end
  end

  defp description_for(field) do
    [definition | _] = Delegation.definitions()
    definition["input_schema"]["properties"][field]["description"]
  end

  defp request do
    %{
      "objective" => "summarize",
      "context" => "repo",
      "constraints" => "read only",
      "expected_output" => "notes",
      "routing_requirements" => %{"hard" => %{"tools" => ["shell"]}}
    }
  end

  defp context do
    {:ok, identity} = HarnessIdentity.new(id: "stub", kind: :external, label: "Stub")

    {:ok, profile} =
      CapabilityProfile.new(identity: identity, availability: :available, tools: [:shell])

    [
      session_id: @session,
      delegation_profiles: [profile],
      delegation_models: %{"stub" => ["stub/model"]}
    ]
  end
end
