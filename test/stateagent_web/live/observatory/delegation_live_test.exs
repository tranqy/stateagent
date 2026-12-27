defmodule StateagentWeb.Observatory.DelegationLiveTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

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

  import Phoenix.LiveViewTest

  test "previews disallowed candidates as ineligible and saves the policy", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observatory/delegation")

    assert has_element?(view, "#delegation-policy-form")
    assert has_element?(view, "#delegation-capability-fingerprint", "Snapshot")
    assert has_element?(view, "[id^=delegation-candidate-native-]", "eligible")

    view
    |> form("#delegation-policy-form", %{
      "delegation" => %{
        "routing_mode" => "automatic",
        "forced_harness" => "",
        "preferred_harness" => "",
        "avoided_harness" => "",
        "disallowed_harness" => "native",
        "cost" => "normal",
        "speed" => "normal",
        "quality" => "normal"
      }
    })
    |> render_submit()

    assert has_element?(view, "[id^=delegation-candidate-native-]", "disallowed")
    refute has_element?(view, "[id^=choose-delegation-candidate-native-]")
    assert has_element?(view, "[id^=delegation-candidate-native-]", "disallowed")
  end

  test "use_candidate pins the chosen harness as an ask-first policy and persists it", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/observatory/delegation")

    assert has_element?(view, "[id^=choose-delegation-candidate-codex-]")

    # The preview lists one candidate per (model, permission mode), so target
    # the handler directly rather than a single button selector.
    render_click(view, "use_candidate", %{"harness" => "codex"})

    # The click pins the candidate: forced harness plus ask-first routing,
    # so the next dispatch stops for an explicit operator choice.
    forced_html = view |> element("#delegation_forced_harness") |> render()
    assert forced_html =~ ~s(selected="" value="codex")

    mode_html = view |> element("#delegation_routing_mode") |> render()
    assert mode_html =~ ~s(selected="" value="ask_first")

    view
    |> form("#delegation-policy-form")
    |> render_submit()

    assert has_element?(view, "#flash-info", "Global delegation policy saved")

    # The ok branch re-renders the form from the saved preference, so the
    # pinned policy stays on the form after the save round-trip.
    forced_html = view |> element("#delegation_forced_harness") |> render()
    assert forced_html =~ ~s(selected="" value="codex")

    mode_html = view |> element("#delegation_routing_mode") |> render()
    assert mode_html =~ ~s(selected="" value="ask_first")
  end

  test "a persisted global policy is reflected in the form on mount", %{conn: conn} do
    {:ok, preference} =
      Stateagent.Delegation.Preference.new(%{
        scope: :global,
        routing_mode: :automatic,
        forced: %{"codex" => []},
        preferred: %{},
        avoided: %{"native" => []},
        disallowed: %{},
        priorities: %{}
      })

    {:ok, _} = Stateagent.Delegation.Preferences.put(preference)

    {:ok, view, _html} = live(conn, ~p"/observatory/delegation")

    forced_html = view |> element("#delegation_forced_harness") |> render()
    assert forced_html =~ ~s(selected="" value="codex")

    avoided_html = view |> element("#delegation_avoided_harness") |> render()
    assert avoided_html =~ ~s(selected="" value="native")

    # Forcing one harness marks every other candidate not_forced (ineligible);
    # avoidance stays a soft signal and automatic mode still resolves to an
    # ask-first outcome for the explicit operator choice.
    assert has_element?(view, "[id^=delegation-candidate-native-]", "not_forced")
    assert has_element?(view, "[id^=delegation-candidate-codex-]", "eligible")
    assert has_element?(view, "#delegation-preview-outcome", "ask_first")
  end

  test "saving one change keeps every choice and priority the form cannot show", %{conn: conn} do
    {:ok, preference} =
      Stateagent.Delegation.Preference.new(%{
        scope: :global,
        routing_mode: :ask_first,
        preferred: %{"claude" => ["model-a"]},
        disallowed: %{"codex" => ["model-b"], "native" => [], "opencode" => []},
        priorities: %{cost: "high", speed: "low", quality: "normal"}
      })

    {:ok, _} = Stateagent.Delegation.Preferences.put(preference)
    {:ok, view, _html} = live(conn, ~p"/observatory/delegation")

    assert has_element?(view, "#delegation_cost option[selected][value=high]")
    assert has_element?(view, "#delegation_speed option[selected][value=low]")

    for kept <- ["Disallow native", "Disallow opencode", "Disallow codex: model-b", "model-a"],
        do: assert(has_element?(view, "#delegation-kept-choices li", kept))

    form = form(view, "#delegation-policy-form", %{"delegation" => %{"quality" => "high"}})
    render_change(form)
    render_submit(form)

    {:ok, saved} = Stateagent.Delegation.Preferences.get(:global)
    assert saved.disallowed == preference.disallowed
    assert saved.preferred == preference.preferred
    assert saved.priorities == %{"cost" => "high", "speed" => "low", "quality" => "high"}

    # Changing the shown harness replaces that entry only.
    view
    |> form("#delegation-policy-form", %{"delegation" => %{"disallowed_harness" => ""}})
    |> render_submit()

    {:ok, saved} = Stateagent.Delegation.Preferences.get(:global)
    assert saved.disallowed == %{"native" => [], "opencode" => []}
  end

  test "changing the shown harness to another one keeps the hidden entries", %{conn: conn} do
    {:ok, preference} =
      Stateagent.Delegation.Preference.new(%{
        scope: :global,
        routing_mode: :ask_first,
        disallowed: %{"claude" => ["model-a"], "native" => ["model-b"], "opencode" => []}
      })

    {:ok, _} = Stateagent.Delegation.Preferences.put(preference)
    {:ok, view, _html} = live(conn, ~p"/observatory/delegation")

    view
    |> form("#delegation-policy-form", %{"delegation" => %{"disallowed_harness" => "codex"}})
    |> render_submit()

    {:ok, saved} = Stateagent.Delegation.Preferences.get(:global)
    assert saved.disallowed == %{"codex" => [], "native" => ["model-b"], "opencode" => []}
  end

  test "manual_only routing keeps eligible candidates but never auto-selects", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observatory/delegation")

    view
    |> form("#delegation-policy-form", %{
      "delegation" => %{
        "routing_mode" => "manual_only",
        "forced_harness" => "",
        "preferred_harness" => "",
        "avoided_harness" => "",
        "disallowed_harness" => "",
        "cost" => "normal",
        "speed" => "normal",
        "quality" => "normal"
      }
    })
    |> render_change()

    assert has_element?(view, "#delegation-preview-outcome", "ask_first")
    assert has_element?(view, "[id^=delegation-candidate-native-]", "eligible")
  end
end
