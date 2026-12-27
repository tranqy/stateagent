defmodule StateagentWeb.Observatory.ProjectsLive do
  @moduledoc "Observatory CRUD for durable project workspace definitions."

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components

  alias Stateagent.Projects
  alias Stateagent.Projects.DirectoryBrowser
  alias Stateagent.Projects.Project

  @impl true
  def mount(_params, _session, socket) do
    projects = Projects.list_projects()

    {:ok,
     socket
     |> assign(:page_title, "Projects")
     |> assign(:project_count, length(projects))
     |> reset_browser()
     |> assign_form(%Project{})
     |> stream(:projects, projects)}
  end

  @impl true
  def handle_event("new_project", _params, socket) do
    {:noreply, socket |> reset_browser() |> assign_form(%Project{})}
  end

  def handle_event("edit_project", %{"id" => id}, socket) do
    case Projects.get_project(id) do
      nil ->
        {:noreply, socket |> refresh_projects() |> put_flash(:error, "Project no longer exists.")}

      project ->
        {:noreply, socket |> reset_browser() |> assign_form(project)}
    end
  end

  def handle_event("validate_project", %{"project" => params}, socket) do
    changeset =
      socket.assigns.editing_project
      |> Projects.change_project(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :project_form, to_form(changeset))}
  end

  def handle_event("save_project", %{"project" => params}, socket) do
    case persist_project(socket.assigns.editing_project, params) do
      {:ok, project} ->
        message =
          if socket.assigns.editing_project.id, do: "Project updated.", else: "Project created."

        {:noreply,
         socket
         |> stream_insert(:projects, project)
         |> assign(:project_count, project_count_after_save(socket, project))
         |> assign_form(%Project{})
         |> put_flash(:info, message)}

      {:error, changeset} ->
        {:noreply, assign(socket, :project_form, to_form(changeset))}
    end
  end

  def handle_event("delete_project", %{"id" => id}, socket) do
    case Projects.get_project(id) do
      nil ->
        {:noreply, socket |> refresh_projects() |> put_flash(:error, "Project no longer exists.")}

      project ->
        {:ok, deleted} = Projects.delete_project(project)

        socket =
          socket
          |> stream_delete(:projects, deleted)
          |> assign(:project_count, max(socket.assigns.project_count - 1, 0))
          |> put_flash(:info, "Project deleted. Existing sessions keep their recorded identity.")

        socket =
          if socket.assigns.editing_project.id == deleted.id,
            do: assign_form(socket, %Project{}),
            else: socket

        {:noreply, socket}
    end
  end

  def handle_event("open_directory_browser", _params, socket) do
    start_path = form_value(socket.assigns.project_form, :folder_path)

    path =
      if is_binary(start_path) and Path.type(start_path) == :absolute, do: start_path, else: nil

    {:noreply, open_browser(socket, path, "")}
  end

  def handle_event("close_directory_browser", _params, socket) do
    {:noreply, reset_browser(socket)}
  end

  def handle_event("browse_directory", %{"path" => path}, socket) when is_binary(path) do
    {:noreply, open_browser(socket, path, socket.assigns.directory_filter)}
  end

  def handle_event("browse_directory", _malformed, socket) do
    {:noreply, browser_error(socket, "The requested directory is malformed.")}
  end

  def handle_event("filter_directories", %{"directory_filter" => filter}, socket)
      when is_binary(filter) do
    {:noreply, filter_browser(socket, filter)}
  end

  def handle_event("filter_directories", %{"value" => filter}, socket) when is_binary(filter) do
    {:noreply, filter_browser(socket, filter)}
  end

  def handle_event("filter_directories", _malformed, socket) do
    {:noreply, browser_error(socket, "The directory filter is malformed.")}
  end

  def handle_event("choose_directory", %{"path" => path}, socket) when is_binary(path) do
    case DirectoryBrowser.browse(path) do
      {:ok, page} ->
        params =
          socket.assigns.project_form
          |> form_params()
          |> Map.put("folder_path", page.path)

        changeset = Projects.change_project(socket.assigns.editing_project, params)

        {:noreply,
         socket
         |> assign(:project_form, to_form(changeset))
         |> reset_browser()}

      {:error, error} ->
        {:noreply, browser_error(socket, error.message)}
    end
  end

  def handle_event("choose_directory", _malformed, socket) do
    {:noreply, browser_error(socket, "The selected directory is malformed.")}
  end

  defp persist_project(%Project{id: nil}, params), do: Projects.create_project(params)
  defp persist_project(%Project{} = project, params), do: Projects.update_project(project, params)

  defp project_count_after_save(socket, %Project{id: id}) do
    if socket.assigns.editing_project.id == id,
      do: socket.assigns.project_count,
      else: socket.assigns.project_count + 1
  end

  defp assign_form(socket, project) do
    socket
    |> assign(:editing_project, project)
    |> assign(:project_form, to_form(Projects.change_project(project)))
  end

  defp reset_browser(socket) do
    socket
    |> assign(:directory_browser_open?, false)
    |> assign(:directory_page, nil)
    |> assign(:directory_filter, "")
    |> assign(:directory_browser_error, nil)
  end

  defp open_browser(socket, path, filter) do
    case DirectoryBrowser.browse(path, filter: filter) do
      {:ok, page} ->
        socket
        |> assign(:directory_browser_open?, true)
        |> assign(:directory_page, page)
        |> assign(:directory_filter, page.filter)
        |> assign(:directory_browser_error, nil)

      {:error, error} ->
        socket
        |> assign(:directory_browser_open?, true)
        |> assign(:directory_browser_error, error.message)
    end
  end

  defp browser_error(socket, message), do: assign(socket, :directory_browser_error, message)

  defp filter_browser(%{assigns: %{directory_page: %{path: path}}} = socket, filter) do
    open_browser(socket, path, filter)
  end

  defp filter_browser(socket, _filter) do
    browser_error(socket, "Open an available browse root before filtering directories.")
  end

  defp form_params(form) do
    %{
      "name" => form_value(form, :name),
      "folder_path" => form_value(form, :folder_path)
    }
  end

  defp form_value(form, field) do
    Phoenix.HTML.Form.input_value(form, field) || ""
  end

  defp refresh_projects(socket) do
    projects = Projects.list_projects()

    socket
    |> assign(:project_count, length(projects))
    |> stream(:projects, projects, reset: true)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:projects} />

      <header class="flex flex-wrap items-end justify-between gap-4">
        <div class="space-y-1">
          <p class="text-xs font-semibold uppercase tracking-[0.18em] text-primary">
            Execution contexts
          </p>
          <h1 class="text-2xl font-semibold tracking-tight">Projects</h1>
          <p class="max-w-2xl text-sm text-base-content/65">
            Give sessions a durable working directory. Paths are resolved to their canonical filesystem identity before they are saved.
          </p>
        </div>
        <button id="new-project" type="button" phx-click="new_project" class="btn btn-outline btn-sm">
          <.icon name="hero-plus" class="size-4" /> New project
        </button>
      </header>

      <div class="grid gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(20rem,0.72fr)]">
        <section class="overflow-hidden rounded-box border border-base-300 bg-base-100">
          <div class="flex items-center justify-between border-b border-base-300 px-4 py-3">
            <h2 class="text-sm font-semibold">Saved projects</h2>
            <span id="project-count" class="badge badge-ghost badge-sm">{@project_count}</span>
          </div>
          <div id="projects" phx-update="stream" class="divide-y divide-base-300">
            <div
              id="no-projects"
              class="hidden only:block p-8 text-center text-sm text-base-content/50"
            >
              No projects yet. Temporary workspaces remain available for every new session.
            </div>
            <article
              :for={{dom_id, project} <- @streams.projects}
              id={dom_id}
              class="group flex flex-col gap-3 p-4 transition-colors hover:bg-base-200/50 sm:flex-row sm:items-center"
            >
              <div class="min-w-0 flex-1">
                <h3 class="font-medium">{project.name}</h3>
                <p
                  class="mt-1 truncate font-mono text-xs text-base-content/55"
                  title={project.folder_path}
                >
                  {project.folder_path}
                </p>
              </div>
              <div class="flex gap-2">
                <button
                  id={"edit-project-#{project.id}"}
                  type="button"
                  phx-click="edit_project"
                  phx-value-id={project.id}
                  class="btn btn-ghost btn-xs"
                >
                  Edit
                </button>
                <button
                  id={"delete-project-#{project.id}"}
                  type="button"
                  phx-click="delete_project"
                  phx-value-id={project.id}
                  data-confirm="Delete this project? Existing sessions retain their event history, but new sessions cannot select it."
                  class="btn btn-ghost btn-xs text-error"
                >
                  Delete
                </button>
              </div>
            </article>
          </div>
        </section>

        <section
          id="project-editor"
          class="h-fit rounded-box border border-base-300 bg-base-100 p-4 lg:sticky lg:top-4"
        >
          <div class="mb-4 flex items-center gap-2">
            <.icon name="hero-folder" class="size-5 text-primary" />
            <h2 class="font-semibold">
              {if(@editing_project.id, do: "Edit project", else: "New project")}
            </h2>
          </div>
          <.form
            for={@project_form}
            id="project-form"
            phx-change="validate_project"
            phx-submit="save_project"
            class="space-y-4"
          >
            <.input field={@project_form[:name]} label="Name" placeholder="Stateagent" />
            <.input
              field={@project_form[:folder_path]}
              label="Folder path"
              placeholder="/absolute/path/to/project"
            />
            <button
              id="open-directory-browser"
              type="button"
              phx-click="open_directory_browser"
              class="btn btn-outline btn-sm w-full justify-center sm:w-auto"
            >
              <.icon name="hero-folder-open" class="size-4" /> Browse folders
            </button>
            <div
              :if={@directory_browser_open?}
              id="directory-browser"
              class="overflow-hidden rounded-box border border-base-300 bg-base-200/35 shadow-sm"
            >
              <div class="flex flex-wrap items-start justify-between gap-3 border-b border-base-300 bg-base-100 px-3 py-3">
                <div class="min-w-0 space-y-1">
                  <p class="text-xs font-semibold uppercase tracking-[0.14em] text-primary">
                    Choose a directory
                  </p>
                  <p
                    :if={@directory_page}
                    id="directory-current-path"
                    class="break-all font-mono text-xs text-base-content/65"
                  >
                    {@directory_page.path}
                  </p>
                </div>
                <button
                  id="close-directory-browser"
                  type="button"
                  phx-click="close_directory_browser"
                  class="btn btn-ghost btn-xs"
                  aria-label="Close directory browser"
                >
                  <.icon name="hero-x-mark" class="size-4" />
                </button>
              </div>

              <div :if={@directory_page} class="space-y-3 p-3">
                <div id="directory-roots" class="flex flex-wrap gap-2" aria-label="Browse roots">
                  <button
                    :for={root <- @directory_page.roots}
                    id={"directory-#{root.id}"}
                    type="button"
                    phx-click="browse_directory"
                    phx-value-path={root.path}
                    class={[
                      "btn btn-xs",
                      if(root.id == @directory_page.root.id, do: "btn-primary", else: "btn-ghost")
                    ]}
                  >
                    {root.label}
                  </button>
                </div>

                <nav id="directory-breadcrumbs" aria-label="Directory breadcrumbs">
                  <ol class="flex flex-wrap items-center gap-1 text-xs">
                    <li :for={crumb <- @directory_page.breadcrumbs} class="flex items-center gap-1">
                      <span
                        :if={crumb != hd(@directory_page.breadcrumbs)}
                        aria-hidden="true"
                        class="text-base-content/35"
                      >/</span>
                      <button
                        id={"directory-#{crumb.id}"}
                        type="button"
                        phx-click="browse_directory"
                        phx-value-path={crumb.path}
                        class="rounded px-1.5 py-1 text-base-content/70 transition hover:bg-base-300 focus-visible:outline-2 focus-visible:outline-primary"
                      >
                        {crumb.label}
                      </button>
                    </li>
                  </ol>
                </nav>

                <div class="flex flex-col gap-2 sm:flex-row">
                  <button
                    :if={@directory_page.parent}
                    id="directory-parent"
                    type="button"
                    phx-click="browse_directory"
                    phx-value-path={@directory_page.parent}
                    class="btn btn-ghost btn-sm"
                  >
                    <.icon name="hero-arrow-up" class="size-4" /> Parent
                  </button>
                  <div id="directory-filter-form" class="min-w-0 flex-1">
                    <label for="directory-filter" class="sr-only">Filter directories</label>
                    <input
                      id="directory-filter"
                      name="directory_filter"
                      value={@directory_filter}
                      type="search"
                      placeholder="Filter directories…"
                      phx-keyup="filter_directories"
                      phx-debounce="150"
                      class="input input-sm w-full"
                    />
                  </div>
                </div>

                <p
                  :if={@directory_browser_error}
                  id="directory-browser-error"
                  role="alert"
                  class="rounded-lg border border-error/25 bg-error/10 px-3 py-2 text-sm text-error"
                >
                  {@directory_browser_error}
                </p>

                <div
                  id="directory-list"
                  class="max-h-64 overflow-y-auto rounded-lg border border-base-300 bg-base-100"
                >
                  <p
                    :if={@directory_page.entries == []}
                    id="directory-empty"
                    class="px-3 py-8 text-center text-sm text-base-content/50"
                  >
                    No matching directories here.
                  </p>
                  <button
                    :for={entry <- @directory_page.entries}
                    id={entry.id}
                    type="button"
                    phx-click="browse_directory"
                    phx-value-path={entry.path}
                    class="flex w-full items-center gap-2 border-b border-base-300 px-3 py-2.5 text-left text-sm transition last:border-b-0 hover:bg-primary/8 focus-visible:bg-primary/10 focus-visible:outline-2 focus-visible:outline-primary"
                  >
                    <.icon name="hero-folder" class="size-4 shrink-0 text-primary" />
                    <span class="truncate">{entry.name}</span>
                  </button>
                </div>

                <div class="flex flex-col-reverse gap-2 border-t border-base-300 pt-3 sm:flex-row sm:items-center sm:justify-between">
                  <p class="text-xs text-base-content/55">
                    Only configured roots and their canonical descendants are visible.
                  </p>
                  <button
                    id="choose-directory"
                    type="button"
                    phx-click="choose_directory"
                    phx-value-path={@directory_page.path}
                    phx-disable-with="Choosing…"
                    class="btn btn-primary btn-sm"
                  >
                    Choose this folder
                  </button>
                </div>
              </div>
              <p
                :if={@directory_browser_error && is_nil(@directory_page)}
                id="directory-browser-error"
                role="alert"
                class="m-3 rounded-lg border border-error/25 bg-error/10 px-3 py-2 text-sm text-error"
              >
                {@directory_browser_error}
              </p>
            </div>
            <p class="text-xs leading-relaxed text-base-content/55">
              The folder must already exist and be accessible. Symlinks are resolved before uniqueness is checked.
            </p>
            <div class="flex justify-end gap-2">
              <button
                :if={@editing_project.id}
                id="cancel-project-edit"
                type="button"
                phx-click="new_project"
                class="btn btn-ghost btn-sm"
              >Cancel</button>
              <.button variant="primary">{if(@editing_project.id,
                do: "Save changes",
                else: "Create project"
              )}</.button>
            </div>
          </.form>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
