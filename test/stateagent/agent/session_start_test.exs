defmodule Stateagent.Agent.SessionStartTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent.SessionStart
  alias Stateagent.Personas
  alias Stateagent.Projects.Project

  # A map-shaped project stands in for the durable project-default columns:
  # resolve/2 reads defaults off the record
  # it is handed, so precedence is testable before the columns exist.
  defp project_with(opts), do: %Project{} |> Map.from_struct() |> Map.merge(Map.new(opts))

  describe "orchestration_pattern resolution" do
    test "defaults to autonomous_delegator with no choices anywhere" do
      assert {:ok, %{orchestration_pattern: :autonomous_delegator, persona: nil}} =
               SessionStart.resolve([])
    end

    test "accepts every spec'd pattern in atom and string form" do
      for pattern <- ~w(autonomous_delegator prompt_feeder serial_pipeline)a do
        assert {:ok, %{orchestration_pattern: ^pattern}} =
                 SessionStart.resolve(orchestration_pattern: pattern)

        assert {:ok, %{orchestration_pattern: ^pattern}} =
                 SessionStart.resolve(orchestration_pattern: Atom.to_string(pattern))
      end
    end

    test "rejects unknown patterns with the original value" do
      assert SessionStart.resolve(orchestration_pattern: :yolo) ==
               {:error, {:invalid_orchestration_pattern, :yolo}}

      assert SessionStart.resolve(orchestration_pattern: "chaos") ==
               {:error, {:invalid_orchestration_pattern, "chaos"}}
    end

    test "explicit session choice wins over the project default" do
      project = project_with(orchestration_pattern: :serial_pipeline)

      assert {:ok, %{orchestration_pattern: :prompt_feeder}} =
               SessionStart.resolve([orchestration_pattern: :prompt_feeder], project)
    end

    test "project default applies when the session did not choose" do
      project = project_with(orchestration_pattern: "serial_pipeline")

      assert {:ok, %{orchestration_pattern: :serial_pipeline}} =
               SessionStart.resolve([], project)
    end

    test "a real project record (no default columns yet) yields the built-in default" do
      assert {:ok, %{orchestration_pattern: :autonomous_delegator}} =
               SessionStart.resolve([], %Project{})
    end
  end

  describe "persona resolution" do
    test "no persona anywhere resolves to nil" do
      assert {:ok, %{persona: nil}} = SessionStart.resolve([])
    end

    test "explicit persona_id snapshots the persona FULL TEXT" do
      {:ok, persona} =
        Personas.create_persona(%{
          name: "Scout",
          description: "Recon first",
          prompt: "You scout ahead. Report bounded findings.",
          composition: "replace",
          tool_allowlist: ["read_file", "list_dir"],
          permission_mode_id: "acceptEdits"
        })

      assert {:ok, %{persona: snapshot}} = SessionStart.resolve(persona_id: persona.id)

      # The FULL-TEXT invariant: the prompt rides verbatim, never an id-only
      # reference.
      assert snapshot["prompt"] == "You scout ahead. Report bounded findings."
      assert snapshot["id"] == persona.id
      assert snapshot["name"] == "Scout"
      assert snapshot["description"] == "Recon first"
      assert snapshot["composition"] == "replace"
      assert snapshot["tool_allowlist"] == ["read_file", "list_dir"]
      assert snapshot["permission_mode_id"] == "acceptEdits"
    end

    test "explicit persona choice wins over the project default persona" do
      {:ok, default} = Personas.create_persona(%{name: "Default", prompt: "Default text."})
      {:ok, chosen} = Personas.create_persona(%{name: "Chosen", prompt: "Chosen text."})

      project = project_with(default_persona_id: default.id)

      assert {:ok, %{persona: %{"id" => chosen_id}}} =
               SessionStart.resolve([persona_id: chosen.id], project)

      assert chosen_id == chosen.id
    end

    test "project default persona applies when the session did not choose" do
      {:ok, default} = Personas.create_persona(%{name: "Fallback", prompt: "Fallback text."})
      project = project_with(default_persona_id: default.id)

      assert {:ok, %{persona: %{"id" => default_id, "prompt" => "Fallback text."}}} =
               SessionStart.resolve([], project)

      assert default_id == default.id
    end

    test "an unresolvable explicit persona fails the start closed" do
      assert SessionStart.resolve(persona_id: "no-such-persona") ==
               {:error, {:persona_not_found, "no-such-persona"}}
    end

    test "a pre-resolved persona_snapshot is validated, not trusted" do
      {:ok, persona} = Personas.create_persona(%{name: "Valid", prompt: "Valid text."})

      {:ok, %{persona: snapshot}} =
        SessionStart.resolve(persona_snapshot: persona_snapshot(persona))

      assert snapshot["prompt"] == "Valid text."

      # The invariant cuts both ways: an id-only reference never passes as a
      # snapshot.
      assert {:error, :invalid_persona_snapshot} =
               SessionStart.resolve(persona_snapshot: %{"id" => persona.id, "name" => "Valid"})
    end

    defp persona_snapshot(persona) do
      {:ok, %{persona: snapshot}} = SessionStart.resolve(persona_id: persona.id)
      snapshot
    end
  end

  describe "restore_persona" do
    test "the spine round-trip is replay-exact: Jason decode restores the identical snapshot" do
      {:ok, persona} =
        Personas.create_persona(%{
          name: "Roundtrip",
          prompt: "Line one\n\nLine three.",
          composition: "layer",
          tool_allowlist: ["bash"]
        })

      {:ok, %{persona: snapshot}} = SessionStart.resolve(persona_id: persona.id)

      # What the spine stores is exactly what Jason makes of the payload.
      {:ok, decoded} = Jason.decode(Jason.encode!(%{"persona" => snapshot}))

      assert decoded["persona"] == snapshot
      assert {:ok, ^snapshot} = SessionStart.restore_persona(decoded["persona"])
    end

    test "id-only references and blank prompts never restore" do
      assert {:error, :invalid_persona_snapshot} = SessionStart.restore_persona(nil)
      assert {:error, :invalid_persona_snapshot} = SessionStart.restore_persona(%{})
      assert {:error, :invalid_persona_snapshot} = SessionStart.restore_persona("Scout")

      assert {:error, :invalid_persona_snapshot} =
               SessionStart.restore_persona(%{
                 "schema_version" => 1,
                 "id" => "p1",
                 "name" => "Scout"
               })

      assert {:error, :invalid_persona_snapshot} =
               SessionStart.restore_persona(%{
                 "schema_version" => 1,
                 "id" => "p1",
                 "name" => "Scout",
                 "prompt" => "   "
               })
    end

    test "malformed fields fail closed" do
      base = %{
        "schema_version" => 1,
        "id" => "p1",
        "name" => "Scout",
        "description" => nil,
        "prompt" => "text",
        "composition" => "layer",
        "tool_allowlist" => [],
        "permission_mode_id" => nil
      }

      assert {:ok, ^base} = SessionStart.restore_persona(base)

      for key <- ["schema_version", "id", "name", "prompt", "composition", "tool_allowlist"] do
        assert {:error, :invalid_persona_snapshot} =
                 SessionStart.restore_persona(Map.delete(base, key))
      end

      assert {:error, :invalid_persona_snapshot} =
               SessionStart.restore_persona(%{base | "composition" => "blend"})

      assert {:error, :invalid_persona_snapshot} =
               SessionStart.restore_persona(%{base | "tool_allowlist" => ["shell", 1]})

      assert {:error, :invalid_persona_snapshot} =
               SessionStart.restore_persona(Map.put(base, "extra", "key"))
    end
  end
end
