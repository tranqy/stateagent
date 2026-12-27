defmodule Stateagent.Workspaces do
  @moduledoc """
  Resolves the filesystem workspace for a session and records the outcome.

  New unprojected sessions exclusively create `.tmp/<session-id>`. Restoration
  may reuse that directory only when `fold/1` finds a durable matching
  `workspace.resolved` event. Project folders are reloaded and revalidated on
  every resolution; persisted paths are never assumed to remain usable.
  """

  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Projects
  alias Stateagent.Projects.Project
  alias Stateagent.Repo
  alias Stateagent.Repository
  alias Stateagent.Workspaces.Error
  alias Stateagent.Workspaces.Workspace

  @type result :: {:ok, Workspace.t()} | {:error, Error.t()}
  @safe_session_id ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,254}\z/

  @doc "Resolves a workspace for a brand-new session and emits its outcome."
  @spec resolve_new(String.t(), Project.t() | integer() | nil) :: result()
  def resolve_new(session_id, project \\ nil) do
    resolve_and_emit(session_id, fn ->
      with {:ok, %Workspace{} = workspace} <- preview_new(session_id, project) do
        materialize_new(workspace)
      end
    end)
  end

  @doc """
  Derives a new session's exact target without creating it or emitting events.

  Project targets are reloaded and canonicalized. Temporary targets are the
  repository-owned `.tmp/<session-id>` path that will later be created.
  """
  @spec preview_new(String.t(), Project.t() | integer() | nil) :: result()
  def preview_new(session_id, project \\ nil) do
    with :ok <- validate_session_id(session_id) do
      preview_selection(session_id, project)
    end
  end

  @doc "Creates/emits a workspace already derived by `preview_new/2`."
  @spec resolve_prepared_new(String.t(), Workspace.t()) :: result()
  def resolve_prepared_new(session_id, %Workspace{} = workspace) do
    resolve_and_emit(session_id, fn ->
      with :ok <- validate_session_id(session_id),
           :ok <- ensure_same_session(workspace, session_id) do
        materialize_new(workspace)
      end
    end)
  end

  @doc "Restores the workspace authorized by a session's durable event history."
  @spec resolve_restoration(String.t(), [Event.t()]) :: result()
  def resolve_restoration(session_id, events) when is_list(events) do
    resolve_and_emit(session_id, fn ->
      with {:ok, %Workspace{} = workspace} <- preview_restoration(session_id, events) do
        {:ok, workspace}
      end
    end)
  end

  @doc "Purely derives and revalidates the durable restoration target."
  @spec preview_restoration(String.t(), [Event.t()]) :: result()
  def preview_restoration(session_id, events) when is_list(events) do
    with :ok <- validate_session_id(session_id),
         {:ok, restored} <- fold(events),
         :ok <- ensure_same_session(restored, session_id) do
      restore(restored)
    end
  end

  @doc "Emits a restoration target already derived by `preview_restoration/2`."
  @spec resolve_prepared_restoration(String.t(), Workspace.t()) :: result()
  def resolve_prepared_restoration(session_id, %Workspace{} = workspace) do
    resolve_and_emit(session_id, fn ->
      with :ok <- validate_session_id(session_id),
           :ok <- ensure_same_session(workspace, session_id) do
        restore(workspace)
      end
    end)
  end

  @doc "Purely folds workspace events into the latest successful durable resolution."
  @spec fold([Event.t() | map()]) :: {:ok, Workspace.t()} | {:error, Error.t()}
  def fold(events) when is_list(events) do
    case Enum.reduce(events, nil, &apply_event/2) do
      %Workspace{} = workspace -> {:ok, workspace}
      nil -> error(:workspace_event_missing, "session has no durable workspace resolution")
    end
  end

  @doc "Folds one event into the workspace accumulator (`fold/1`'s incremental form)."
  @spec apply_event(Event.t() | map(), nil | Workspace.t()) :: nil | Workspace.t()
  def apply_event(event, acc), do: fold_event(event, acc)

  defp fold_event(%{type: "workspace.resolved", session_id: session_id, payload: payload}, acc)
       when is_binary(session_id) and is_map(payload) do
    with 1 <- payload["schema_version"],
         {:ok, kind} <- event_kind(payload["kind"], payload["project_id"]),
         path when is_binary(path) <- payload["path"] do
      %Workspace{
        session_id: session_id,
        kind: kind,
        path: path,
        project_id: payload["project_id"]
      }
    else
      _invalid -> acc
    end
  end

  defp fold_event(_event, acc), do: acc

  defp preview_selection(session_id, nil) do
    {:ok,
     %Workspace{
       session_id: session_id,
       kind: :temporary,
       path: Path.join(Repository.temporary_root(), session_id)
     }}
  end

  defp preview_selection(session_id, %Project{} = project),
    do: resolve_project(session_id, project)

  defp preview_selection(session_id, project_id) when is_integer(project_id) do
    case Repo.get(Project, project_id) do
      nil ->
        error(:project_not_found, "selected project does not exist", %{project_id: project_id})

      project ->
        resolve_project(session_id, project)
    end
  end

  defp preview_selection(_session_id, project) do
    error(:invalid_project, "project selection must be a Project, integer id, or nil", %{
      project: inspect(project)
    })
  end

  defp materialize_new(%Workspace{kind: :temporary} = workspace) do
    expected = Path.join(Repository.temporary_root(), workspace.session_id)

    if workspace.path == expected do
      create_temporary(workspace.session_id)
    else
      error(:workspace_path_mismatch, "prepared temporary workspace path changed", %{
        expected: expected,
        actual: workspace.path
      })
    end
  end

  defp materialize_new(%Workspace{kind: :project} = workspace), do: restore(workspace)

  defp resolve_project(session_id, %Project{} = project) do
    case Projects.canonical_directory(project.folder_path) do
      {:ok, path} ->
        {:ok,
         %Workspace{
           session_id: session_id,
           kind: :project,
           path: path,
           project_id: project.id
         }}

      {:error, reason} ->
        error(:project_unavailable, "project folder is not currently accessible", %{
          project_id: project.id,
          reason: reason
        })
    end
  end

  defp create_temporary(session_id) do
    root = Repository.temporary_root()
    path = Path.join(root, session_id)

    with :ok <- mkdir_root(root),
         :ok <- mkdir_exclusive(path) do
      {:ok, %Workspace{session_id: session_id, kind: :temporary, path: path}}
    end
  end

  defp mkdir_root(root) do
    with :ok <- File.mkdir_p(root),
         {:ok, ^root} <- Projects.canonical_directory(root) do
      :ok
    else
      {:ok, canonical} ->
        error(:temporary_root_unavailable, "temporary workspace root changed identity", %{
          path: root,
          canonical_path: canonical
        })

      {:error, reason} ->
        error(:temporary_root_unavailable, "temporary workspace root could not be created", %{
          path: root,
          reason: reason
        })
    end
  end

  defp mkdir_exclusive(path) do
    case File.mkdir(path) do
      :ok ->
        :ok

      {:error, :eexist} ->
        error(:workspace_collision, "workspace already exists for a new session", %{path: path})

      {:error, reason} ->
        error(:workspace_create_failed, "temporary workspace could not be created", %{
          path: path,
          reason: reason
        })
    end
  end

  defp restore(%Workspace{kind: :temporary} = workspace) do
    expected = Path.join(Repository.temporary_root(), workspace.session_id)

    if workspace.path != expected do
      error(
        :workspace_path_mismatch,
        "durable temporary workspace path is not repository-owned",
        %{expected: expected, actual: workspace.path}
      )
    else
      case Projects.canonical_directory(expected) do
        {:ok, ^expected} ->
          {:ok, workspace}

        {:ok, canonical} ->
          error(:workspace_path_mismatch, "temporary workspace canonical path changed", %{
            expected: expected,
            actual: canonical
          })

        {:error, reason} ->
          error(
            :restored_workspace_unavailable,
            "restored temporary workspace is not accessible",
            %{path: expected, reason: reason}
          )
      end
    end
  end

  defp restore(%Workspace{kind: :project, project_id: project_id} = restored) do
    with {:ok, %Workspace{} = current} <- preview_selection(restored.session_id, project_id),
         true <- current.path == restored.path do
      {:ok, current}
    else
      false ->
        error(:workspace_path_mismatch, "project workspace changed since it was resolved", %{
          expected: restored.path
        })

      {:error, %Error{} = resolver_error} ->
        {:error, resolver_error}
    end
  end

  defp validate_session_id(session_id)
       when is_binary(session_id) and byte_size(session_id) <= 255 do
    if Regex.match?(@safe_session_id, session_id) and session_id not in [".", ".."] do
      :ok
    else
      error(:unsafe_session_id, "session id is not a safe path segment")
    end
  end

  defp validate_session_id(_session_id),
    do: error(:unsafe_session_id, "session id is not a safe path segment")

  defp ensure_same_session(%Workspace{session_id: session_id}, session_id), do: :ok

  defp ensure_same_session(_workspace, _session_id),
    do: error(:workspace_session_mismatch, "workspace event belongs to another session")

  defp resolve_and_emit(session_id, resolver) do
    case resolver.() do
      {:ok, %Workspace{} = workspace} ->
        payload = workspace_payload(workspace)

        case emit(session_id, "workspace.resolved", payload) do
          :ok -> {:ok, workspace}
          {:error, event_error} -> {:error, event_error}
        end

      {:error, %Error{} = resolver_error} ->
        case emit(session_id, "workspace.failed", failure_payload(resolver_error)) do
          :ok -> {:error, resolver_error}
          {:error, event_error} -> {:error, event_error}
        end
    end
  end

  defp emit(session_id, type, payload) do
    provenance = Events.provenance(:harness, "workspace-resolver")

    case Events.emit(session_id, type, payload, provenance: provenance) do
      {:ok, _event} ->
        :ok

      {:error, changeset} ->
        error(:event_persistence_failed, "workspace outcome could not be recorded", %{
          errors: inspect(changeset.errors)
        })
    end
  end

  defp workspace_payload(workspace) do
    %{
      "schema_version" => 1,
      "kind" => Atom.to_string(workspace.kind),
      "path" => workspace.path,
      "project_id" => workspace.project_id
    }
  end

  defp failure_payload(resolver_error) do
    %{
      "schema_version" => 1,
      "code" => Atom.to_string(resolver_error.code),
      "message" => resolver_error.message,
      "details" => stringify_values(resolver_error.details)
    }
  end

  defp stringify_values(map) do
    Map.new(map, fn {key, value} ->
      {to_string(key), if(is_atom(value), do: Atom.to_string(value), else: value)}
    end)
  end

  defp event_kind("project", project_id) when is_integer(project_id), do: {:ok, :project}
  defp event_kind("temporary", nil), do: {:ok, :temporary}
  defp event_kind(_kind, _project_id), do: :error

  defp error(code, message, details \\ %{}),
    do: {:error, %Error{code: code, message: message, details: details}}
end
