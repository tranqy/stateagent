defmodule StateagentWeb.Observatory.GuideLiveTest do
  use StateagentWeb.ConnCase, async: true

  setup :log_in_operator

  import Phoenix.LiveViewTest

  test "renders every concept section", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observatory/guide")

    for section <-
          ~w(loop tools session workspaces permission-gate event-spine system-prompt agent-harness-boundary approval-timeline runners provider-compatibility model-selection permission-selection) do
      assert has_element?(view, "section##{section}")
    end

    assert has_element?(view, "#ownership-diagram", "Agent runner owns")
    assert has_element?(view, "#directory-browser-boundary", "canonical browse roots")
    assert has_element?(view, "#selection-launch-order", "selection.requested")
    assert has_element?(view, "#selection-launch-order", "session.started")
    assert has_element?(view, "#selection-rejection-boundary", "selection.rejected")
    assert has_element?(view, "#provider-evidence-layers")
    assert has_element?(view, "#provider-compatibility-matrix")
    assert has_element?(view, "#provider-compatibility-fail-closed")

    for layer <- ~w(fixture automated runtime operator) do
      assert has_element?(view, "#provider-evidence-#{layer}")
    end

    for provider <- ~w(claude codex opencode) do
      assert has_element?(view, "#provider-compatibility-#{provider}")
    end

    for runner <- ~w(native claude codex opencode) do
      assert has_element?(view, "#selection-runner-#{runner}")
    end

    for step <-
          ~w(agent-requested harness-evaluated operator-decided tool-executed result-returned agent-resumed) do
      assert has_element?(view, "#approval-step-#{step}")
    end
  end

  test "each section links into the source viewer", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observatory/guide")

    # Plain file links.
    for file <- [
          "lib/stateagent/tool.ex",
          "lib/stateagent/tools.ex",
          "lib/stateagent/tools/bash.ex",
          "lib/stateagent/agent/session.ex",
          "lib/stateagent/agent.ex",
          "lib/stateagent/projects.ex",
          "lib/stateagent/projects/directory_browser.ex",
          "lib/stateagent/workspaces.ex",
          "lib/stateagent/selections.ex",
          "lib/stateagent/events/transcript.ex",
          "lib/stateagent/agent/system_prompt.ex",
          "lib/stateagent/runner.ex"
        ] do
      assert has_element?(view, "a[href='/observatory/source/#{file}']"),
             "missing source link for #{file}"
    end
  end

  test "line links highlight the code they name", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/observatory/guide")

    for {name, {file, text}} <- StateagentWeb.Observatory.GuideLive.anchors() do
      lines = file |> File.read!() |> String.split("\n")
      number = Enum.find_index(lines, &String.contains?(&1, text)) + 1

      assert has_element?(view, "a[href='/observatory/source/#{file}#L#{number}']"),
             "no link for #{name} at #{file}:#{number}"
    end

    linked = html |> LazyHTML.from_document() |> LazyHTML.query("a[href*='#L']") |> Enum.count()
    assert linked == map_size(StateagentWeb.Observatory.GuideLive.anchors())
  end

  test "the Observatory nav links to the guide from other pages", %{conn: conn} do
    stub_native_capabilities()
    {:ok, view, _html} = live(conn, ~p"/observatory")
    render_async(view)
    assert has_element?(view, "#nav-guide[href='/observatory/guide']")

    {:ok, view, _html} = live(conn, ~p"/observatory/guide")
    assert has_element?(view, "#nav-guide.btn-primary")
  end

  defp stub_native_capabilities do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      Req.Test.json(conn, %{
        "data" => [%{"id" => Stateagent.LLM.ChatCompletions.default_model()}]
      })
    end)
  end
end
