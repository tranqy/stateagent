defmodule Stateagent.Delegation.PersonaInheritanceTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent.SessionStart
  alias Stateagent.Delegation.{CapabilityProfile, HarnessIdentity, Lifecycle, Preference}
  alias Stateagent.Events
  alias Stateagent.Personas
  alias Stateagent.Projects
  alias Stateagent.Test.DelegationStubRunner
  alias Stateagent.Tools.Delegation

  setup do
    root = Path.join(System.tmp_dir!(), "delegation-persona-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, project} = Projects.create_project(%{name: "Persona inheritance", folder_path: root})
    on_exit(fn -> File.rm_rf!(root) end)
    %{project: project}
  end

  test "layer and replace snapshots ride requested, launched, and child session.started", %{
    project: project
  } do
    for composition <- [:layer, :replace] do
      session = "persona-#{composition}-#{Ecto.UUID.generate()}"
      {persona, parent_snapshot} = persona_snapshot(composition)
      expected = child_snapshot(parent_snapshot)

      assert {:ok, encoded} =
               Delegation.run(
                 request("inherit #{composition}", true),
                 context(session, project, parent_snapshot)
               )

      delegation_id = Jason.decode!(encoded)["delegation_id"]
      child_id = "delegation-#{delegation_id}"

      assert_receive {:delegation_stub_started, _pid, "inherit " <> mode, _workspace}
      assert mode == Atom.to_string(composition)

      parent_events = Events.list_session(session)
      requested = Enum.find(parent_events, &(&1.type == "delegation.requested"))
      launched = Enum.find(parent_events, &(&1.type == "delegation.launched"))
      started = Enum.find(Events.list_session(child_id), &(&1.type == "session.started"))

      assert requested.payload["persona"] == expected
      assert launched.payload["persona"] == expected
      assert started.payload["persona"] == expected
      assert started.payload["persona"]["prompt"] == persona.prompt
      assert started.payload["persona"]["composition"] == Atom.to_string(composition)
      assert started.payload["persona"]["permission_mode_id"] == nil
      assert started.payload["persona"]["tool_allowlist"] == []
    end
  end

  test "a durable full-text snapshot survives Lifecycle restart and hard persona delete", %{
    project: project
  } do
    session = "persona-replay-#{Ecto.UUID.generate()}"
    {persona, parent_snapshot} = persona_snapshot(:replace)
    expected = child_snapshot(parent_snapshot)

    {:ok, preference} =
      Preference.new(scope: :session, scope_id: session, routing_mode: :ask_first)

    parent_context = context(session, project, parent_snapshot, [preference])
    assert {:ok, encoded} = Delegation.run(request("replay exact", false), parent_context)
    delegation_id = Jason.decode!(encoded)["delegation_id"]

    requested = Enum.find(Events.list_session(session), &(&1.type == "delegation.requested"))
    assert requested.payload["persona"] == expected
    assert requested.payload["persona"]["prompt"] == "Full replay text for replace."

    assert {:ok, _deleted} = Personas.delete_persona(persona)
    restart_lifecycle()

    decision_context = Keyword.delete(parent_context, :persona_snapshot)

    assert {:ok, decided} =
             Delegation.run(
               %{
                 "action" => "decide",
                 "delegation_id" => delegation_id,
                 "decision" => "approve",
                 "harness_id" => "stub",
                 "model_id" => "claude/stub"
               },
               decision_context
             )

    assert Jason.decode!(decided)["status"] in ["running", "completed"]
    assert_receive {:delegation_stub_started, _pid, "replay exact", _workspace}

    child_id = "delegation-#{delegation_id}"
    launched = Enum.find(Events.list_session(session), &(&1.type == "delegation.launched"))
    started = Enum.find(Events.list_session(child_id), &(&1.type == "session.started"))

    assert launched.payload["persona"] == expected
    assert started.payload["persona"] == expected
    assert started.payload["persona"]["prompt"] == "Full replay text for replace."
    assert Personas.get_persona(persona.id) == nil
  end

  defp persona_snapshot(composition) do
    {:ok, persona} =
      Personas.create_persona(%{
        name: "Persona #{composition} #{Ecto.UUID.generate()}",
        prompt: "Full replay text for #{composition}.",
        composition: composition,
        tool_allowlist: ["bash", "read_file"],
        permission_mode_id: "persona/wide"
      })

    {:ok, %{persona: snapshot}} = SessionStart.resolve(persona_id: persona.id)
    {persona, snapshot}
  end

  defp child_snapshot(parent_snapshot) do
    parent_snapshot
    |> Map.put("permission_mode_id", nil)
    |> Map.put("tool_allowlist", [])
  end

  defp request(objective, explicit_harness?) do
    %{
      "objective" => objective,
      "context" => "repository",
      "constraints" => "bounded",
      "expected_output" => "result",
      "routing_requirements" => %{}
    }
    |> maybe_put("harness_id", explicit_harness? && "stub")
    |> maybe_put("model_id", explicit_harness? && "claude/stub")
  end

  defp context(session, project, persona_snapshot, preferences \\ []) do
    {:ok, identity} = HarnessIdentity.new(id: "stub", kind: :external, label: "Stub")
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: :available)

    [
      session_id: session,
      workspace: %Stateagent.Workspaces.Workspace{
        session_id: session,
        kind: :project,
        path: project.folder_path,
        project_id: project.id
      },
      persona_snapshot: persona_snapshot,
      delegation_profiles: [profile],
      delegation_models: %{"stub" => ["claude/stub"]},
      delegation_preferences: preferences,
      delegation_runner_lookup: fn "stub" -> {:ok, DelegationStubRunner} end,
      test_pid: self()
    ]
  end

  defp restart_lifecycle do
    pid = Process.whereis(Lifecycle)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    assert Supervisor.restart_child(Stateagent.Supervisor, Stateagent.Delegation.Lifecycle) in [
             {:error, :running},
             {:error, :restarting}
           ]

    _ = :sys.get_state(Lifecycle)
  end

  defp maybe_put(map, _key, false), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
