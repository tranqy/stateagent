defmodule StateagentWeb.Observatory.PersonasLiveTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

  import Phoenix.LiveViewTest

  alias Stateagent.Delegation.Preference
  alias Stateagent.Delegation.Preferences
  alias Stateagent.Personas

  setup do
    previous = Application.get_env(:stateagent, :observatory_capability_loader)

    Application.put_env(
      :stateagent,
      :observatory_capability_loader,
      Stateagent.Test.ObservatoryCapabilityCatalog
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:stateagent, :observatory_capability_loader, previous),
        else: Application.delete_env(:stateagent, :observatory_capability_loader)
    end)

    :ok
  end

  test "creates, validates, edits, and deletes a persona through stable controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observatory/personas")

    assert has_element?(view, "#persona-form")
    assert has_element?(view, "#personas[phx-update='stream']")
    assert has_element?(view, "#no-personas")

    # Required fields: name and prompt.
    html =
      view
      |> form("#persona-form", %{"persona" => %{"name" => "", "prompt" => ""}})
      |> render_submit()

    assert html =~ "can&#39;t be blank"

    view
    |> form("#persona-form", %{
      "persona" => %{
        "name" => "Careful reviewer",
        "description" => "Reads before it writes",
        "prompt" => "You are a careful reviewer. Verify before acting.",
        "composition" => "layer",
        "tool_allowlist" => "read_file, bash",
        "permission_mode_id" => ""
      }
    })
    |> render_submit()

    [persona] = Personas.list_personas()
    assert persona.name == "Careful reviewer"
    assert persona.composition == :layer
    assert persona.tool_allowlist == ["read_file", "bash"]
    assert has_element?(view, "#personas-#{persona.id}", "Careful reviewer")
    assert has_element?(view, "#persona-count", "1")

    # Creating saved the persona in place: the editor now offers its routing
    # signals (a persona preference needs the persisted persona id).
    assert has_element?(view, "#persona-preference-editor")

    view |> element("#edit-persona-#{persona.id}") |> render_click()
    assert has_element?(view, "#cancel-persona-edit")

    view
    |> form("#persona-form", %{
      "persona" => %{
        "name" => "Renamed reviewer",
        "prompt" => "You are a careful reviewer. Verify before acting."
      }
    })
    |> render_submit()

    assert has_element?(view, "#personas-#{persona.id}", "Renamed reviewer")

    view |> element("#delete-persona-#{persona.id}") |> render_click()
    refute has_element?(view, "#personas-#{persona.id}")
    assert has_element?(view, "#persona-count", "0")
    assert Personas.list_personas() == []
  end

  test "lists the valid tools and rejects an unknown one without losing the form", %{conn: conn} do
    old =
      Stateagent.Repo.insert!(%Personas.Persona{
        name: "Old",
        prompt: "Prompt",
        tool_allowlist: ["read"]
      })

    {:ok, view, _html} = live(conn, ~p"/observatory/personas")

    for name <- Stateagent.Tools.names() do
      assert has_element?(view, "#persona-tool-names", name)
    end

    view |> element("#edit-persona-#{old.id}") |> render_click()
    assert has_element?(view, "#persona_tool_allowlist[value='read']")

    view |> form("#persona-form", %{"persona" => %{"name" => "Renamed"}}) |> render_submit()
    assert has_element?(view, "#persona-form", "has unknown tools: read")
    assert has_element?(view, "#persona_tool_allowlist[value='read']")
    assert Personas.get_persona!(old.id).name == "Old"

    view
    |> form("#persona-form", %{"persona" => %{"tool_allowlist" => "read_file"}})
    |> render_submit()

    assert Personas.get_persona!(old.id).tool_allowlist == ["read_file"]
  end

  test "duplicate names surface the uniqueness error without losing the form", %{conn: conn} do
    {:ok, _persona} = Personas.create_persona(%{"name" => "Dup", "prompt" => "First"})

    {:ok, view, _html} = live(conn, ~p"/observatory/personas")

    html =
      view
      |> form("#persona-form", %{"persona" => %{"name" => "Dup", "prompt" => "Second"}})
      |> render_submit()

    assert html =~ "already been taken"
    assert length(Personas.list_personas()) == 1
  end

  test "saves persona routing signals with harness-id validation, failing early on unknown harnesses",
       %{
         conn: conn
       } do
    {:ok, persona} = Personas.create_persona(%{"name" => "Router", "prompt" => "Route well."})

    {:ok, view, _html} = live(conn, ~p"/observatory/personas")
    view |> element("#edit-persona-#{persona.id}") |> render_click()

    assert has_element?(view, "#persona-preference-form")
    assert has_element?(view, "#persona-preference-form option[value='native']")
    assert has_element?(view, "#persona-preference-form option[value='codex']")

    view
    |> form("#persona-preference-form", %{
      "persona_preference" => %{
        "routing_mode" => "ask_first",
        "preferred_harness" => "codex",
        "avoided_harness" => "",
        "cost" => "low",
        "speed" => "normal",
        "quality" => "high"
      }
    })
    |> render_submit()

    assert has_element?(view, "#flash-info", "Persona routing signals saved")

    {:ok, saved} = Preferences.get(:persona, Integer.to_string(persona.id))
    assert saved.scope == :persona
    assert saved.routing_mode == :ask_first
    assert saved.preferred == %{"codex" => []}
    assert saved.priorities == %{"cost" => "low", "speed" => "normal", "quality" => "high"}

    # Soft signals only: forced/disallowed never reach the form.
    refute has_element?(view, "#persona-preference-form select[name*='forced']")

    # An unknown harness fails at save time — the persisted policy is untouched.
    # (Submitted directly: the select itself cannot carry a value that is not
    # one of the installed harnesses.)
    render_submit(view, "save_persona_preference", %{
      "persona_preference" => %{
        "routing_mode" => "automatic",
        "preferred_harness" => "missing-harness",
        "avoided_harness" => "also-missing",
        "cost" => "normal",
        "speed" => "normal",
        "quality" => "normal"
      }
    })

    assert has_element?(view, "#persona-preference-error[role='alert']", "missing-harness")
    assert has_element?(view, "#persona-preference-error[role='alert']", "also-missing")

    {:ok, untouched} = Preferences.get(:persona, Integer.to_string(persona.id))
    assert untouched.preferred == %{"codex" => []}
  end

  test "editing a persona loads its persisted routing signals", %{conn: conn} do
    {:ok, persona} = Personas.create_persona(%{"name" => "Loadable", "prompt" => "Load me."})

    {:ok, preference} =
      Preference.new(%{
        scope: :persona,
        scope_id: Integer.to_string(persona.id),
        routing_mode: :manual_only,
        preferred: %{"claude" => []},
        avoided: %{"native" => []}
      })

    {:ok, _} = Preferences.put(preference)

    {:ok, view, _html} = live(conn, ~p"/observatory/personas")
    view |> element("#edit-persona-#{persona.id}") |> render_click()

    preferred_html = view |> element("#persona_preference_preferred_harness") |> render()
    assert preferred_html =~ ~s(selected="" value="claude")

    avoided_html = view |> element("#persona_preference_avoided_harness") |> render()
    assert avoided_html =~ ~s(selected="" value="native")

    mode_html = view |> element("#persona_preference_routing_mode") |> render()
    assert mode_html =~ ~s(selected="" value="manual_only")
  end

  test "saving routing signals keeps what the form cannot show", %{conn: conn} do
    {:ok, persona} = Personas.create_persona(%{"name" => "Keeper", "prompt" => "Keep me."})
    scope_id = Integer.to_string(persona.id)

    {:ok, preference} =
      Preference.new(%{
        scope: :persona,
        scope_id: scope_id,
        preferred: %{"claude" => ["model-a"], "not-installed" => []},
        avoided: %{"codex" => [], "native" => ["model-b"]},
        priorities: %{cost: "high", speed: "low"}
      })

    {:ok, _} = Preferences.put(preference)
    {:ok, view, _html} = live(conn, ~p"/observatory/personas")
    view |> element("#edit-persona-#{persona.id}") |> render_click()

    assert has_element?(view, "#persona_preference_cost option[selected][value=high]")
    assert has_element?(view, "#persona_preference_speed option[selected][value=low]")
    assert has_element?(view, "#persona-preference-kept-choices li", "Avoid native: model-b")

    form =
      form(view, "#persona-preference-form", %{"persona_preference" => %{"quality" => "high"}})

    render_change(form)
    render_submit(form)

    {:ok, saved} = Preferences.get(:persona, scope_id)
    assert saved.preferred == preference.preferred
    assert saved.avoided == preference.avoided
    assert saved.priorities == %{"cost" => "high", "speed" => "low", "quality" => "high"}

    # Another persona starts from its own policy, not from this one.
    {:ok, other} = Personas.create_persona(%{"name" => "Other", "prompt" => "Blank."})
    {:ok, view, _html} = live(conn, ~p"/observatory/personas")
    view |> element("#edit-persona-#{persona.id}") |> render_click()
    view |> element("#edit-persona-#{other.id}") |> render_click()
    refute has_element?(view, "#persona-preference-kept-choices")
    view |> form("#persona-preference-form") |> render_submit()
    {:ok, saved} = Preferences.get(:persona, Integer.to_string(other.id))
    assert saved.preferred == %{}
  end

  test "navigation exposes the Personas surface", %{conn: conn} do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      Req.Test.json(conn, %{
        "data" => [%{"id" => Stateagent.LLM.ChatCompletions.default_model()}]
      })
    end)

    {:ok, view, _html} = live(conn, ~p"/observatory")
    render_async(view)
    assert has_element?(view, "#nav-personas[href='/observatory/personas']")

    {:ok, view, _html} = live(conn, ~p"/observatory/personas")
    assert has_element?(view, "#nav-personas.btn-primary")
  end
end
