defmodule StateagentWeb.Observatory.ProjectsLiveTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

  import Phoenix.LiveViewTest

  alias Stateagent.Projects

  setup do
    root = Path.join(System.tmp_dir!(), "stateagent-project-live-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    {:ok, root} = Projects.canonical_directory(root)
    on_exit(fn -> File.rm_rf!(root) end)
    previous_roots = Application.get_env(:stateagent, :project_browse_roots)
    Application.put_env(:stateagent, :project_browse_roots, [{"Test workspace", root}])

    on_exit(fn ->
      if previous_roots,
        do: Application.put_env(:stateagent, :project_browse_roots, previous_roots),
        else: Application.delete_env(:stateagent, :project_browse_roots)
    end)

    %{root: root}
  end

  test "browses, filters, chooses, and saves a directory while retaining direct entry", %{
    conn: conn,
    root: root
  } do
    alpha = Path.join(root, "Alpha")
    beta = Path.join(root, "Beta")
    nested = Path.join(alpha, "Nested")
    File.mkdir_p!(nested)
    File.mkdir!(beta)
    File.write!(Path.join(root, "private.txt"), "never render me")

    {:ok, view, _html} = live(conn, ~p"/observatory/projects")
    view |> element("#open-directory-browser") |> render_click()

    assert has_element?(view, "#directory-browser")
    assert has_element?(view, "#directory-current-path", root)
    assert has_element?(view, "#directory-roots [id^='directory-root-']", "Test workspace")
    assert has_element?(view, "#directory-breadcrumbs")
    assert has_element?(view, "#directory-filter")
    assert has_element?(view, "#directory-list button", "Alpha")
    refute has_element?(view, "#directory-list", "private.txt")

    view |> element("#directory-filter") |> render_keyup(%{"value" => "bet"})
    assert has_element?(view, "#directory-list button", "Beta")
    refute has_element?(view, "#directory-list button", "Alpha")

    view |> element("#directory-filter") |> render_keyup(%{"value" => ""})
    view |> element("#directory-list button", "Alpha") |> render_click()
    assert has_element?(view, "#directory-parent")
    assert has_element?(view, "#directory-list button", "Nested")

    view |> element("#choose-directory") |> render_click()
    refute has_element?(view, "#directory-browser")
    assert has_element?(view, "#project_folder_path[value='#{alpha}']")

    view
    |> form("#project-form", %{"project" => %{"name" => "Browsed", "folder_path" => alpha}})
    |> render_submit()

    assert [%{name: "Browsed", folder_path: ^alpha}] = Projects.list_projects()

    direct = Path.join(root, "Direct")
    File.mkdir!(direct)

    view
    |> form("#project-form", %{"project" => %{"name" => "Direct", "folder_path" => direct}})
    |> render_submit()

    assert Enum.any?(Projects.list_projects(), &(&1.folder_path == direct))
  end

  test "reports malicious, malformed, and stale navigation without changing the form", %{
    conn: conn,
    root: root
  } do
    child = Path.join(root, "Child")
    outside = Path.join(System.tmp_dir!(), "stateagent-outside-#{Ecto.UUID.generate()}")
    File.mkdir!(child)
    File.mkdir!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)

    {:ok, view, _html} = live(conn, ~p"/observatory/projects")

    view
    |> form("#project-form", %{"project" => %{"name" => "Kept", "folder_path" => root}})
    |> render_change()

    view |> element("#open-directory-browser") |> render_click()
    render_click(view, "browse_directory", %{"path" => outside})
    assert has_element?(view, "#directory-browser-error", "outside the configured browse roots")
    assert has_element?(view, "#project_name[value='Kept']")

    render_click(view, "browse_directory", %{})
    assert has_element?(view, "#directory-browser-error", "malformed")

    view |> element("#close-directory-browser") |> render_click()
    render_keyup(view, "filter_directories", %{"value" => "anything"})
    refute has_element?(view, "#directory-browser")

    view |> element("#open-directory-browser") |> render_click()

    File.rm_rf!(child)
    render_click(view, "browse_directory", %{"path" => child})
    assert has_element?(view, "#directory-browser-error", "no longer exists")
    assert has_element?(view, "#directory-current-path", root)

    render_click(view, "choose_directory", %{"path" => outside})
    assert has_element?(view, "#directory-browser-error", "outside the configured browse roots")
    assert has_element?(view, "#project_folder_path[value='#{root}']")
  end

  test "renders empty and unavailable-root states with accessible controls", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/observatory/projects")
    view |> element("#open-directory-browser") |> render_click()

    assert has_element?(view, "#directory-empty")
    assert has_element?(view, "#close-directory-browser[aria-label='Close directory browser']")

    Application.put_env(:stateagent, :project_browse_roots, [])
    view |> element("#close-directory-browser") |> render_click()
    view |> element("#open-directory-browser") |> render_click()

    assert has_element?(
             view,
             "#directory-browser-error[role='alert']",
             "No accessible browse roots"
           )

    refute has_element?(view, "#choose-directory")
  end

  test "creates, validates, edits, and deletes projects through stable controls", %{
    conn: conn,
    root: root
  } do
    {:ok, view, _html} = live(conn, ~p"/observatory/projects")

    assert has_element?(view, "#project-form")
    assert has_element?(view, "#projects[phx-update='stream']")
    assert has_element?(view, "#no-projects")

    html =
      view
      |> form("#project-form", %{
        "project" => %{"name" => "Demo", "folder_path" => Path.join(root, "missing")}
      })
      |> render_submit()

    assert html =~ "does not exist"

    folder = Path.join(root, "demo")
    File.mkdir!(folder)

    view
    |> form("#project-form", %{"project" => %{"name" => "Demo", "folder_path" => folder}})
    |> render_submit()

    [project] = Projects.list_projects()
    assert has_element?(view, "#projects-#{project.id}", "Demo")
    assert has_element?(view, "#project-count", "1")

    view |> element("#edit-project-#{project.id}") |> render_click()
    assert has_element?(view, "#cancel-project-edit")

    view
    |> form("#project-form", %{"project" => %{"name" => "Renamed", "folder_path" => folder}})
    |> render_submit()

    assert has_element?(view, "#projects-#{project.id}", "Renamed")

    view |> element("#delete-project-#{project.id}") |> render_click()
    refute has_element?(view, "#projects-#{project.id}")
    assert has_element?(view, "#project-count", "0")
    assert Projects.list_projects() == []
  end

  test "navigation exposes the Projects surface", %{conn: conn} do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      Req.Test.json(conn, %{
        "data" => [%{"id" => Stateagent.LLM.ChatCompletions.default_model()}]
      })
    end)

    {:ok, view, _html} = live(conn, ~p"/observatory")
    render_async(view)
    assert has_element?(view, "#nav-projects[href='/observatory/projects']")

    {:ok, view, _html} = live(conn, ~p"/observatory/projects")
    assert has_element?(view, "#nav-projects.btn-primary")
  end
end
