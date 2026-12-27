defmodule Stateagent.PersonasTest do
  use Stateagent.DataCase

  alias Stateagent.Delegation.{CapabilityProfile, CapabilitySnapshot, HarnessIdentity}
  alias Stateagent.Personas
  alias Stateagent.Personas.Persona

  defp profile(id, availability \\ :available) do
    {:ok, identity} = HarnessIdentity.new(id: id, kind: :external, label: String.upcase(id))
    {:ok, profile} = CapabilityProfile.new(identity: identity, availability: availability)
    profile
  end

  describe "personas" do
    test "persists defaults, lists, updates, and deletes" do
      assert {:ok, %Persona{} = persona} =
               Personas.create_persona(%{name: "Architect", prompt: "You plan systems."})

      assert persona.name == "Architect"
      assert persona.prompt == "You plan systems."
      assert persona.description == nil
      assert persona.composition == :layer
      assert persona.tool_allowlist == []
      assert persona.permission_mode_id == nil

      assert Personas.list_personas() == [persona]
      assert Personas.get_persona!(persona.id) == persona

      assert {:ok, updated} =
               Personas.update_persona(persona, %{
                 description: "Plans work",
                 composition: "replace",
                 tool_allowlist: ["bash", "read_file"],
                 permission_mode_id: "acceptEdits"
               })

      assert updated.description == "Plans work"
      assert updated.composition == :replace
      assert updated.tool_allowlist == ["bash", "read_file"]
      assert updated.permission_mode_id == "acceptEdits"

      assert {:ok, %Persona{}} = Personas.delete_persona(updated)
      assert Personas.list_personas() == []
    end

    test "requires name and prompt, trims surrounding whitespace" do
      assert {:error, changeset} = Personas.create_persona(%{})
      assert "can't be blank" in errors_on(changeset).name
      assert "can't be blank" in errors_on(changeset).prompt

      assert {:error, blank_prompt} =
               Personas.create_persona(%{name: "  Padded  ", prompt: "   "})

      assert "can't be blank" in errors_on(blank_prompt).prompt

      assert {:ok, persona} = Personas.create_persona(%{name: "  Padded  ", prompt: " Prompt "})
      assert persona.name == "Padded"
      assert persona.prompt == "Prompt"
    end

    test "enforces unique names in the changeset and database" do
      assert {:ok, _persona} = Personas.create_persona(%{name: "Unique", prompt: "One"})

      assert {:error, changeset} = Personas.create_persona(%{name: "Unique", prompt: "Two"})
      assert "has already been taken" in errors_on(changeset).name

      assert {:error, db_changeset} =
               %Persona{}
               |> Persona.changeset(%{name: "Unique", prompt: "Three"})
               |> Repo.insert()

      assert "has already been taken" in errors_on(db_changeset).name
    end

    test "rejects invalid composition values" do
      assert {:error, changeset} =
               Personas.create_persona(%{name: "Bad", prompt: "Prompt", composition: "clobber"})

      assert "is invalid" in errors_on(changeset).composition
    end

    test "tool allowlist trims, deduplicates, and drops blanks; rejects invalid input" do
      assert {:ok, persona} =
               Personas.create_persona(%{
                 name: "Tools",
                 prompt: "Prompt",
                 tool_allowlist: [" bash ", "read_file", "bash", ""]
               })

      assert persona.tool_allowlist == ["bash", "read_file"]

      # non-list and non-string-element inputs fail the {:array, :string} cast
      for bad <- ["not-a-list", ["bash", 42], %{}] do
        assert {:error, changeset} =
                 Personas.create_persona(%{name: "Bad", prompt: "Prompt", tool_allowlist: bad})

        assert "is invalid" in errors_on(changeset).tool_allowlist
      end
    end

    test "tool allowlist rejects names that match no tool" do
      attrs = %{name: "Typo", prompt: "Prompt", tool_allowlist: ["read_file", "read", "grep"]}

      assert {:error, changeset} = Personas.create_persona(attrs)
      assert "has unknown tools: read, grep" in errors_on(changeset).tool_allowlist
    end

    test "a persona saved with an unknown tool still loads, and must be fixed to be saved" do
      persona = Repo.insert!(%Persona{name: "Old", prompt: "Prompt", tool_allowlist: ["read"]})

      assert Personas.get_persona!(persona.id).tool_allowlist == ["read"]

      assert {:error, changeset} = Personas.update_persona(persona, %{name: "Renamed"})
      assert "has unknown tools: read" in errors_on(changeset).tool_allowlist

      assert {:ok, fixed} = Personas.update_persona(persona, %{tool_allowlist: ["read_file"]})
      assert fixed.tool_allowlist == ["read_file"]
    end

    test "normalizes blank permission_mode_id to nil and trims values" do
      assert {:ok, persona} =
               Personas.create_persona(%{
                 name: "Modes",
                 prompt: "Prompt",
                 permission_mode_id: "  acceptEdits  "
               })

      assert persona.permission_mode_id == "acceptEdits"

      assert {:ok, cleared} =
               Personas.update_persona(persona, %{permission_mode_id: ""})

      assert cleared.permission_mode_id == nil
    end

    test "change_persona returns a validating changeset" do
      changeset = Personas.change_persona(%Persona{}, %{name: "Demo", prompt: "Prompt"})
      assert changeset.valid?
      assert get_field(changeset, :composition) == :layer
    end
  end

  describe "validate_harness_ids/2" do
    test "accepts ids known to the profiles, regardless of availability" do
      profiles = [
        profile("claude"),
        profile("codex", :unavailable)
      ]

      assert Personas.validate_harness_ids(["claude", "codex"], profiles) == :ok
    end

    test "accepts a capability snapshot in place of profiles" do
      profiles = [profile("claude")]
      {:ok, snapshot} = CapabilitySnapshot.from_public(profiles, %{"claude" => []})

      assert Personas.validate_harness_ids(["claude"], snapshot) == :ok
    end

    test "reports unknown ids sorted and deduplicated" do
      profiles = [profile("claude"), profile("codex")]

      assert {:error, {:unknown_harness_ids, unknown}} =
               Personas.validate_harness_ids(["zed", "claude", "zed"], profiles)

      assert unknown == ["zed"]
    end

    test "accepts an empty id list without profiles" do
      assert Personas.validate_harness_ids([], []) == :ok
    end
  end
end
