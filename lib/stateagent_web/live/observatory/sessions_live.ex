defmodule StateagentWeb.Observatory.SessionsLive do
  @moduledoc """
  Observatory session list: every session the event log knows about, with
  its derived state, event count, and token usage — updating live off the
  firehose. Each summary is annotated with `alive?` (is a session process
  currently registered for that id?), shown as a "live" indicator distinct
  from the event-derived state.

  Rendering stays a pure fold over the log; the one command path — the
  "New session" form — goes through `Stateagent.Agent.start_session/2`
  (never `Stateagent.Events.Sessions`, which is read-only by contract).
  """

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components

  alias Stateagent.Agent
  alias Stateagent.Agent.ContextStrategy
  alias Stateagent.Agent.SessionStart
  alias Stateagent.Diagnostics
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions
  alias Stateagent.Personas
  alias Stateagent.Projects
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.OpenCode.Server, as: OpenCodeServer
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Selections
  alias Stateagent.Workspaces
  alias Stateagent.Workspaces.Files, as: WorkspaceFiles

  @impl true
  def mount(_params, _session, socket) do
    # Subscribe before loading so nothing emitted mid-mount is missed;
    # apply_event/2 dedupes the overlap by timestamp below.
    if connected?(socket) do
      Events.subscribe_firehose()
      OpenCodeServer.subscribe()
    end

    summaries = Sessions.list_summaries()

    socket =
      socket
      |> assign(:page_title, "Observatory")
      |> assign(:runner_options, Catalog.options())
      |> assign(:opencode_server, OpenCodeServer.status())
      |> assign_projects()
      |> assign(:draft_session_id, Agent.generate_session_id())
      |> assign(:model_capabilities, nil)
      |> assign(:permission_acknowledgement, nil)
      |> assign(:permission_acknowledged_by, nil)
      |> assign(:persona_permission_mode_id, nil)
      |> assign(:model_load_ref, 0)
      |> assign(:model_load_key, nil)
      |> assign(:model_launch_ready?, false)
      |> assign(:native_context_strategy, "full_conversation")
      |> assign(:model_picker, loading_model_picker("native"))
      |> assign(:permission_picker, loading_permission_picker("native"))
      |> assign(:file_mention, empty_file_mention())
      |> assign(
        :form,
        to_form(
          %{
            "prompt" => "",
            "runner" => "native",
            "context_strategy" => "full_conversation",
            "model_id" => "",
            "permission_mode_id" => "",
            "permission_mode_confirmation" => "false",
            "system" => "",
            "project_id" => "temporary",
            "persona_id" => "",
            "orchestration_pattern" => ""
          },
          as: :new_session
        )
      )
      |> assign(:persona_options, persona_options())
      |> assign(:by_id, Map.new(summaries, &{&1.session_id, &1}))
      |> sort_summaries()

    socket = if connected?(socket), do: load_model_capabilities(socket, "native"), else: socket

    {:ok, socket}
  end

  @impl true
  def handle_event("session_setup_changed", %{"new_session" => params} = event, socket) do
    submitted_context_strategy = Map.get(params, "context_strategy")
    params = complete_form_params(params)
    runner_id = Map.get(params, "runner", "native")
    previous_runner_id = selected_runner_id(socket)
    target = Map.get(event, "_target", [])
    runner_changed? = target == ["new_session", "runner"]
    project_changed? = target == ["new_session", "project_id"]
    directory_aware_project_changed? = project_changed? and runner_id in ["claude", "opencode"]

    persona_changed? = target == ["new_session", "persona_id"]
    permission_changed? = target == ["new_session", "permission_mode_id"]
    model_changed? = target == ["new_session", "model_id"]

    native_context_strategy =
      if previous_runner_id == "native" do
        valid_native_context_strategy(
          submitted_context_strategy,
          socket.assigns.native_context_strategy
        )
      else
        socket.assigns.native_context_strategy
      end

    params =
      cond do
        runner_changed? ->
          params
          |> Map.put("model_id", "")
          |> Map.put("permission_mode_id", "")
          |> Map.put(
            "context_strategy",
            if(runner_id == "native", do: native_context_strategy, else: "full_conversation")
          )
          |> Map.put("permission_mode_confirmation", "false")

        permission_changed? or model_changed? or persona_changed? ->
          Map.put(params, "permission_mode_confirmation", "false")

        project_changed? ->
          Map.put(params, "permission_mode_confirmation", "false")

        true ->
          params
      end

    invalidate_acknowledgement? =
      runner_changed? or permission_changed? or model_changed? or project_changed? or
        persona_changed?

    socket =
      socket
      |> assign(:native_context_strategy, native_context_strategy)
      |> assign(:form, to_form(params, as: :new_session))
      |> then(fn socket ->
        if invalidate_acknowledgement?,
          do:
            assign(socket,
              permission_acknowledgement: nil,
              permission_acknowledged_by: nil
            ),
          else: socket
      end)

    socket = if project_changed?, do: clear_file_mention(socket), else: socket

    cond do
      runner_changed? or directory_aware_project_changed? ->
        {:noreply, load_model_capabilities(socket, runner_id)}

      target in [
        ["new_session", "model_id"],
        ["new_session", "permission_mode_id"],
        ["new_session", "permission_mode_confirmation"],
        ["new_session", "persona_id"]
      ] ->
        {:noreply, update_model_preview(socket)}

      true ->
        {:noreply, if(project_changed?, do: update_model_preview(socket), else: socket)}
    end
  end

  def handle_event("file_mention_query", params, socket),
    do: start_file_mention_search(params, socket, false)

  def handle_event("file_mention_browse", params, socket),
    do: start_file_mention_search(params, socket, true)

  def handle_event("file_mention_dismiss", %{"composer" => "new-session"}, socket),
    do: {:noreply, clear_file_mention(socket)}

  def handle_event("file_mention_dismiss", _params, socket), do: {:noreply, socket}

  def handle_event("refresh_model_capabilities", _params, socket) do
    params =
      socket.assigns.form.params
      |> complete_form_params()
      |> Map.put("permission_mode_confirmation", "false")

    socket = assign(socket, :form, to_form(params, as: :new_session))
    socket = assign(socket, :permission_acknowledgement, nil)
    socket = assign(socket, :permission_acknowledged_by, nil)
    {:noreply, load_model_capabilities(socket, selected_runner_id(socket))}
  end

  @impl true
  def handle_event("start_session", %{"new_session" => params}, socket) do
    system = params |> Map.get("system", "") |> String.trim()
    runner_id = Map.get(params, "runner", "native")
    project_id = Map.get(params, "project_id", "temporary")

    prompt = params |> Map.get("prompt", "") |> String.trim()

    case parse_project(project_id) do
      {:error, :invalid_project} ->
        {:noreply, put_flash(socket, :error, "Unknown project selection.")}

      {:ok, project} ->
        session_id = socket.assigns.draft_session_id

        case validate_start_submission(socket, runner_id, params, prompt) do
          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}

          {:ok, runner, model_id, permission_mode_id, expected_selections,
           permission_acknowledgement} ->
            opts = [runner: runner]
            {:ok, context_strategy} = ContextStrategy.normalize(params["context_strategy"])
            opts = Keyword.put(opts, :context_strategy, context_strategy)
            opts = if model_id, do: Keyword.put(opts, :model_id, model_id), else: opts

            opts =
              if permission_mode_id,
                do: Keyword.put(opts, :permission_mode_id, permission_mode_id),
                else: opts

            opts = Keyword.put(opts, :expected_selections, expected_selections)
            opts = Keyword.put(opts, :capability_loader, capability_loader())

            opts =
              if permission_acknowledgement,
                do:
                  Keyword.put(
                    opts,
                    :permission_acknowledgement,
                    permission_acknowledgement
                  ),
                else: opts

            opts = if system == "", do: opts, else: Keyword.put(opts, :system, system)

            persona_id = normalize_optional_id(params["persona_id"])
            opts = if persona_id, do: Keyword.put(opts, :persona_id, persona_id), else: opts

            pattern = normalize_optional_id(params["orchestration_pattern"])
            opts = if pattern, do: Keyword.put(opts, :orchestration_pattern, pattern), else: opts

            opts = Keyword.put(opts, :session_id, session_id)
            opts = if project, do: Keyword.put(opts, :project_id, project), else: opts

            case Agent.start_session(prompt, opts) do
              {:ok, ^session_id} ->
                {:noreply, push_navigate(socket, to: ~p"/observatory/session/#{session_id}")}

              {:error, reason} ->
                if Enum.any?(Events.list_session(session_id), &(&1.type == "workspace.failed")) do
                  {:noreply,
                   socket
                   |> put_flash(:error, workspace_error(reason))
                   |> push_navigate(to: ~p"/observatory/session/#{session_id}")}
                else
                  {:noreply, put_flash(socket, :error, start_error(reason))}
                end
            end
        end
    end
  end

  def handle_event("start_opencode_server", _params, socket) do
    case OpenCodeServer.ensure_available() do
      {:ok, status} ->
        socket =
          socket
          |> assign(:opencode_server, status)
          |> put_flash(:info, open_code_started_message(status))

        socket =
          if selected_runner_id(socket) == "opencode",
            do: load_model_capabilities(socket, "opencode"),
            else: socket

        {:noreply, socket}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not start OpenCode"))}
    end
  end

  def handle_event("stop_opencode_server", _params, socket) do
    case OpenCodeServer.stop() do
      :ok ->
        {:noreply,
         socket
         |> assign(:opencode_server, OpenCodeServer.status())
         |> put_flash(:info, "Stopped the app-managed OpenCode server.")}

      {:error, :not_owned} ->
        {:noreply,
         put_flash(socket, :error, "This OpenCode server was started outside Stateagent.")}
    end
  end

  @impl true
  def handle_info({:stateagent_event, %Event{} = event}, socket) do
    current = socket.assigns.by_id[event.session_id]

    # Live broadcasts race the initial load and may already be represented
    # in the loaded summaries. Persisted ids make that overlap unambiguous;
    # deferred broadcasts (batched tokens, not yet persisted) always fold —
    # their rows cannot be in a summary loaded earlier.
    if current && event.id && (is_nil(current.last_event_id) || event.id <= current.last_event_id) do
      {:noreply, socket}
    else
      summary = Sessions.apply_event(current, event)

      {:noreply,
       socket
       |> assign(:by_id, Map.put(socket.assigns.by_id, event.session_id, summary))
       |> sort_summaries()}
    end
  end

  def handle_info({:opencode_server, status}, socket) do
    {:noreply, assign(socket, :opencode_server, status)}
  end

  @impl true
  def handle_async({:model_capabilities, runner_id, ref}, {:ok, result}, socket) do
    if current_model_load?(socket, runner_id, ref) do
      socket = assign(socket, :model_load_key, nil)

      case result do
        {:ok, %Capabilities{runner_id: ^runner_id} = capabilities} ->
          {:noreply,
           socket
           |> assign(:model_capabilities, capabilities)
           |> update_model_preview()}

        {:ok, %Capabilities{runner_id: other}} ->
          {:noreply,
           model_load_error(socket, "Runner returned a catalog for #{other}, not #{runner_id}.")}

        {:ok, _other} ->
          {:noreply, model_load_error(socket, "Runner returned an invalid model catalog.")}

        {:error, reason} ->
          {:noreply, model_load_error(socket, capability_error(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_async({:model_capabilities, runner_id, ref}, {:exit, reason}, socket) do
    if current_model_load?(socket, runner_id, ref),
      do:
        {:noreply,
         socket
         |> assign(:model_load_key, nil)
         |> model_load_error(capability_error(reason))},
      else: {:noreply, socket}
  end

  def handle_async({:file_mentions, request}, {:ok, result}, socket) do
    if current_file_mention?(socket, request) do
      mention =
        case result do
          {:ok, %{paths: paths, truncated?: truncated?}} ->
            %{socket.assigns.file_mention | status: :ready, paths: paths, truncated?: truncated?}

          {:error, _safe_reason} ->
            %{socket.assigns.file_mention | status: :error, paths: [], truncated?: false}
        end

      {:noreply, assign(socket, :file_mention, mention)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:file_mentions, request}, {:exit, _reason}, socket) do
    if current_file_mention?(socket, request) do
      {:noreply,
       assign(socket, :file_mention, %{
         socket.assigns.file_mention
         | status: :error,
           paths: [],
           truncated?: false
       })}
    else
      {:noreply, socket}
    end
  end

  defp sort_summaries(socket) do
    summaries =
      socket.assigns.by_id
      |> Map.values()
      |> Enum.map(&Map.put(&1, :alive?, Agent.alive?(&1.session_id)))
      |> Enum.sort_by(& &1.last_event_at, {:desc, DateTime})

    assign(socket, :summaries, summaries)
  end

  defp start_file_mention_search(
         %{
           "composer" => "new-session",
           "authority" => authority,
           "query" => query,
           "generation" => generation
         },
         socket,
         browse?
       )
       when is_binary(query) and is_integer(generation) do
    with {:ok, project} <- selected_file_project(socket),
         true <- authority == Integer.to_string(project.id) do
      request = %{
        composer: "new-session",
        authority: authority,
        query: query,
        generation: generation,
        browse?: browse?
      }

      mention = %{
        active?: true,
        status: :loading,
        paths: [],
        truncated?: false,
        browse?: browse?,
        request: request
      }

      {:noreply,
       socket
       |> cancel_file_mention_search()
       |> assign(:file_mention, mention)
       |> start_async({:file_mentions, request}, fn ->
         WorkspaceFiles.search(project.folder_path, query, browse?: browse?)
       end)}
    else
      _unavailable -> {:noreply, clear_file_mention(socket)}
    end
  end

  defp start_file_mention_search(_params, socket, _browse?),
    do: {:noreply, clear_file_mention(socket)}

  defp selected_file_project(socket) do
    with {:ok, id} <- parse_project(socket.assigns.form[:project_id].value),
         true <- is_integer(id),
         %{} = project <- Projects.get_project(id) do
      {:ok, project}
    else
      _unavailable -> {:error, :unavailable}
    end
  end

  defp file_mention_authority(socket) do
    case selected_file_project(socket) do
      {:ok, project} -> Integer.to_string(project.id)
      {:error, :unavailable} -> nil
    end
  end

  defp file_mention_authority_from_form(form) do
    with {:ok, id} <- parse_project(form[:project_id].value),
         true <- is_integer(id) do
      Integer.to_string(id)
    else
      _unavailable -> nil
    end
  end

  defp current_file_mention?(socket, request) do
    socket.assigns.file_mention.request == request and
      file_mention_authority(socket) == request.authority
  end

  defp empty_file_mention do
    %{
      active?: false,
      status: :ready,
      paths: [],
      truncated?: false,
      browse?: false,
      request: nil
    }
  end

  defp clear_file_mention(socket) do
    socket
    |> cancel_file_mention_search()
    |> assign(:file_mention, empty_file_mention())
  end

  defp cancel_file_mention_search(%{assigns: %{file_mention: %{request: nil}}} = socket),
    do: socket

  defp cancel_file_mention_search(socket),
    do: cancel_async(socket, {:file_mentions, socket.assigns.file_mention.request})

  defp open_code_started_message(%{state: :owned}),
    do: "Started an app-managed OpenCode server. You can stop it here when finished."

  defp open_code_started_message(%{state: :external}),
    do: "Connected to an externally managed OpenCode server; Stateagent will not stop it."

  defp workspace_options(projects) do
    [{"Temporary workspace — isolated for this session", "temporary"}] ++
      Enum.map(projects, &{"#{&1.name} — #{&1.folder_path}", Integer.to_string(&1.id)})
  end

  # The paths the form shows are kept, so a confirmation can be checked
  # against what the operator saw.
  defp assign_projects(socket) do
    projects = Projects.list_projects()

    socket
    |> assign(:project_options, workspace_options(projects))
    |> assign(:shown_project_paths, Map.new(projects, &{&1.id, &1.folder_path}))
  end

  # A confirmation covers the path the form showed. If the project has moved
  # since, show the new path and ask again.
  defp refresh_moved_workspace(socket) do
    form = socket.assigns.form

    with true <- confirmation_checked?(form[:permission_mode_confirmation].value),
         {:ok, project} <- selected_file_project(socket),
         true <- project.folder_path != socket.assigns.shown_project_paths[project.id] do
      params = Map.put(form.params, "permission_mode_confirmation", "false")

      socket
      |> assign_projects()
      |> assign(:form, to_form(params, as: :new_session))
      |> put_flash(
        :error,
        "This project's workspace path changed. Check the new path, then confirm again."
      )
    else
      _unchanged -> socket
    end
  end

  # The mode the selected persona (or the project's default persona) sets
  # when the operator chooses none, resolved as the session start does it.
  defp persona_permission_mode_id(socket) do
    form = socket.assigns.form
    persona_id = normalize_optional_id(form[:persona_id].value)

    with {:ok, project_id} <- parse_project(form[:project_id].value || "temporary"),
         project = project_id && Projects.get_project(project_id),
         {:ok, %{persona: persona}} <- SessionStart.resolve([persona_id: persona_id], project) do
      SessionStart.permission_mode_id(persona)
    else
      _unresolved -> nil
    end
  end

  defp persona_options do
    Enum.map(Personas.list_personas(), &{&1.name, Integer.to_string(&1.id)})
  end

  defp orchestration_pattern_options do
    Enum.map(SessionStart.orchestration_patterns(), fn pattern ->
      {orchestration_pattern_label(pattern), Atom.to_string(pattern)}
    end)
  end

  defp orchestration_pattern_label(:autonomous_delegator), do: "Autonomous delegator"
  defp orchestration_pattern_label(:prompt_feeder), do: "Prompt feeder"
  defp orchestration_pattern_label(:serial_pipeline), do: "Serial pipeline"

  defp parse_project("temporary"), do: {:ok, nil}

  defp parse_project(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id > 0 -> {:ok, id}
      _other -> {:error, :invalid_project}
    end
  end

  defp parse_project(_value), do: {:error, :invalid_project}

  defp workspace_error(reason),
    do: Diagnostics.format_error(reason, "Workspace resolution failed")

  defp start_error(%SelectionError{} = reason),
    do: Diagnostics.format_error(reason, "Could not start session")

  defp start_error({:selection_preview_changed, _expected, _actual}),
    do: "Runner capabilities changed after preview. Refresh the selections and confirm again."

  defp start_error({:permission_acknowledgement_required, _context}),
    do: "Confirm the broader access for this permission mode before launch."

  defp start_error({:permission_acknowledgement_invalid, _context}),
    do: "The confirmed permission context changed. Refresh the selections and confirm again."

  defp start_error({:selection_semantics_changed, _expected, _actual}),
    do: "Runner selection semantics changed. Refresh the selections before launch."

  defp start_error({:persona_not_found, _id}),
    do: "The selected persona no longer exists. Refresh the page and choose again."

  defp start_error({:tool_allowlist_unsupported, _runner_id}),
    do:
      "This persona has a tool allowlist, which only the Native runner can enforce. " <>
        "Choose the Native runner, or a persona without an allowlist."

  defp start_error({:invalid_orchestration_pattern, _value}),
    do: "Unknown orchestration pattern. Pick one of the listed values."

  defp start_error(reason), do: Diagnostics.format_error(reason, "Could not start session")

  defp complete_form_params(params) do
    Map.merge(
      %{
        "prompt" => "",
        "runner" => "native",
        "context_strategy" => "full_conversation",
        "model_id" => "",
        "permission_mode_id" => "",
        "permission_mode_confirmation" => "false",
        "system" => "",
        "project_id" => "temporary",
        "persona_id" => "",
        "orchestration_pattern" => ""
      },
      params
    )
  end

  defp selected_runner_id(socket), do: socket.assigns.form[:runner].value || "native"

  defp load_model_capabilities(socket, runner_id) do
    ref = socket.assigns.model_load_ref + 1
    key = {:model_capabilities, runner_id, ref}

    socket = cancel_model_load(socket)

    params =
      socket.assigns.form.params
      |> complete_form_params()
      |> Map.put("permission_mode_confirmation", "false")

    socket = assign(socket, :form, to_form(params, as: :new_session))

    previous =
      case socket.assigns.model_capabilities do
        %Capabilities{runner_id: ^runner_id} = capabilities -> capabilities
        _other -> nil
      end

    opts = capability_opts(socket, previous)
    loader = capability_loader()

    socket
    |> assign(:permission_acknowledgement, nil)
    |> assign(:permission_acknowledged_by, nil)
    |> assign(:model_load_ref, ref)
    |> assign(:model_load_key, key)
    |> assign(:model_launch_ready?, false)
    |> assign(:model_picker, loading_model_picker(runner_id))
    |> assign(:permission_picker, loading_permission_picker(runner_id))
    |> start_async(key, fn ->
      loader.capabilities(runner_id, opts)
    end)
  end

  defp cancel_model_load(%{assigns: %{model_load_key: nil}} = socket), do: socket

  defp cancel_model_load(%{assigns: %{model_load_key: key}} = socket) do
    cancel_async(socket, key)
  end

  defp capability_opts(socket, previous) do
    project_id = socket.assigns.form[:project_id].value || "temporary"

    opts =
      with {:ok, project} <- parse_project(project_id),
           {:ok, workspace} <-
             Workspaces.preview_new(socket.assigns.draft_session_id, project) do
        [directory: workspace.path, workspace: workspace]
      else
        {:error, _reason} -> []
      end

    if previous, do: Keyword.put(opts, :previous_capabilities, previous), else: opts
  end

  defp capability_loader do
    Application.get_env(:stateagent, :observatory_capability_loader, Catalog)
  end

  defp current_model_load?(socket, runner_id, ref) do
    selected_runner_id(socket) == runner_id and socket.assigns.model_load_ref == ref
  end

  defp update_model_preview(
         %{assigns: %{model_capabilities: %Capabilities{} = capabilities}} = socket
       ) do
    socket =
      socket
      |> refresh_moved_workspace()
      |> assign(:persona_permission_mode_id, persona_permission_mode_id(socket))

    runner_id = selected_runner_id(socket)
    model_id = normalize_optional_id(socket.assigns.form[:model_id].value)
    chosen_mode_id = normalize_optional_id(socket.assigns.form[:permission_mode_id].value)
    persona_mode_id = socket.assigns.persona_permission_mode_id
    permission_mode_id = chosen_mode_id || persona_mode_id

    preview =
      Selections.preview(
        runner_id,
        [model_id: model_id, permission_mode_id: permission_mode_id],
        capabilities: capabilities
      )

    acknowledgement = preview_acknowledgement(socket, preview)

    # Server-verified operator identity: the acknowledgement is bound to
    # the principal from the plug-stamped signed session, so a submission
    # is only honored when the same operator identity confirms it.
    acknowledged_by =
      if is_nil(acknowledgement), do: nil, else: current_operator(socket)

    picker = ready_model_picker(runner_id, capabilities, preview)

    permission_picker =
      ready_permission_picker(
        runner_id,
        capabilities,
        preview,
        not is_nil(acknowledgement)
      )
      |> label_persona_default(is_nil(chosen_mode_id) and not is_nil(persona_mode_id))

    launch_ready? = picker.launch_ready? and permission_picker.launch_ready?

    socket
    |> assign(:permission_acknowledgement, acknowledgement)
    |> assign(:permission_acknowledged_by, acknowledged_by)
    |> assign(:model_picker, picker)
    |> assign(:permission_picker, permission_picker)
    |> assign(:model_launch_ready?, launch_ready?)
  end

  defp update_model_preview(socket), do: socket

  defp label_persona_default(%{effective: %{} = effective} = picker, true),
    do: %{picker | effective: %{effective | source_label: "Persona default"}}

  defp label_persona_default(picker, _persona_default?), do: picker

  defp validate_start_submission(socket, runner_id, params, prompt) do
    case catalog_runner(runner_id) do
      :error ->
        {:error, "Unknown runner selection."}

      {:ok, _runner} when prompt == "" ->
        {:error, "Prompt cannot be empty."}

      {:ok, _runner} ->
        with {:ok, context_strategy} <- ContextStrategy.normalize(params["context_strategy"]),
             :ok <- ContextStrategy.supported(context_strategy, runner_id) do
          validate_selection_submission(socket, runner_id, params)
        else
          {:error, {:context_strategy_unsupported, _, _}} ->
            {:error,
             "Summary + working memory is currently available only for the native runner."}

          {:error, _reason} ->
            {:error, "Unknown context strategy selection."}
        end
    end
  end

  defp validate_selection_submission(socket, runner_id, params) do
    model_id = normalize_optional_id(Map.get(params, "model_id"))
    permission_mode_id = normalize_optional_id(Map.get(params, "permission_mode_id"))
    confirmed? = confirmation_checked?(Map.get(params, "permission_mode_confirmation"))

    with {:ok, runner} <- catalog_runner(runner_id),
         %Capabilities{runner_id: ^runner_id, availability: :available} = capabilities <-
           socket.assigns.model_capabilities,
         true <-
           socket.assigns.model_picker.status == :ready and
             socket.assigns.permission_picker.status == :ready,
         {:ok, %{model: model, permission_mode: permission_mode} = policy} <-
           Selections.preview(
             runner,
             [
               model_id: model_id,
               permission_mode_id: permission_mode_id || socket.assigns.persona_permission_mode_id
             ],
             capabilities: capabilities
           ),
         true <- not is_nil(model) and not is_nil(permission_mode),
         :ok <-
           validate_permission_confirmation(
             socket,
             policy,
             confirmed?,
             socket.assigns.permission_acknowledgement
           ) do
      acknowledgement = socket.assigns.permission_acknowledgement

      {:ok, runner, model_id, permission_mode_id, SelectionPolicy.to_event_payload(policy),
       acknowledgement}
    else
      :error ->
        {:error, "Unknown runner selection."}

      nil ->
        {:error, "Choose a model and permission mode before starting this session."}

      false ->
        {:error, "Wait for current model and permission catalogs before starting this session."}

      %Capabilities{} ->
        {:error, availability_message(socket.assigns.model_capabilities)}

      {:error, %SelectionError{message: message}} ->
        {:error, message}

      {:error, :permission_confirmation_required} ->
        {:error, "Confirm the broader access for this permission mode before launch."}

      {:error, {:permission_acknowledgement_invalid, _context}} ->
        {:error, "The confirmed permission context changed. Refresh and confirm it again."}

      {:error, _reason} ->
        {:error, "The selected model or permission mode is not supported by this runner."}
    end
  end

  defp catalog_runner(runner_id) do
    case Catalog.fetch(runner_id) do
      {:ok, runner} -> {:ok, runner}
      :error -> :error
    end
  end

  defp normalize_optional_id(nil), do: nil

  defp normalize_optional_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      id -> id
    end
  end

  defp loading_model_picker(runner_id) do
    %{
      status: :loading,
      runner_label: runner_label_for(runner_id),
      provider_label: nil,
      message: nil
    }
  end

  defp loading_permission_picker(runner_id) do
    %{
      status: :loading,
      runner_label: runner_label_for(runner_id),
      provider_label: nil,
      message: nil
    }
  end

  defp ready_model_picker(runner_id, capabilities, preview) do
    available_models =
      if capabilities.availability == :available,
        do: Enum.filter(capabilities.models, &(&1.availability == :available)),
        else: []

    effective =
      case preview do
        {:ok, %{model: nil}} ->
          nil

        {:ok, %{model: selection}} ->
          %{
            id: selection.effective.id,
            label: selection.effective.label,
            source_label: selection_source_label(selection.source),
            kind_label: model_kind_label(selection.effective.metadata[:selection_kind]),
            stability_note: model_stability_note(selection.effective.metadata[:stability])
          }

        {:error, _reason} ->
          nil
      end

    display_only_models =
      capabilities.models
      |> Enum.reject(&(&1 in available_models))
      |> Enum.map(fn model ->
        availability =
          if capabilities.availability == :available,
            do: model.availability,
            else: capabilities.availability

        %{
          id: model.id,
          dom_id: Base.url_encode64(model.id, padding: false),
          label: model.label,
          availability: availability
        }
      end)

    message = preview_message(capabilities, preview, effective)

    %{
      status: :ready,
      runner_label: runner_label_for(runner_id),
      provider_label: capabilities.provider_id,
      availability: capabilities.availability,
      options: model_options(available_models),
      display_only_models: display_only_models,
      effective: effective,
      prompt: if(effective, do: "Use default — #{effective.label}", else: "Choose a model"),
      message: message,
      source: source_view(capabilities.source),
      launch_ready?: capabilities.availability == :available and not is_nil(effective)
    }
  end

  defp ready_permission_picker(runner_id, capabilities, preview, confirmed?) do
    available_modes =
      if capabilities.availability == :available,
        do: Enum.filter(capabilities.permission_modes, &(&1.availability == :available)),
        else: []

    effective =
      case preview do
        {:ok, %{permission_mode: nil}} ->
          nil

        {:ok, %{permission_mode: selection} = policy} ->
          mode = selection.effective

          %{
            id: mode.id,
            label: mode.label,
            description: mode.description,
            source_label: selection_source_label(selection.source),
            filesystem_label: filesystem_consequence(mode.filesystem),
            commands_label: command_consequence(mode.commands),
            network_label: network_consequence(mode.network),
            confirmation_required?: SelectionPolicy.confirmation_required?(policy)
          }

        {:error, _reason} ->
          nil
      end

    display_only_modes =
      capabilities.permission_modes
      |> Enum.reject(&(&1 in available_modes))
      |> Enum.map(fn mode ->
        availability =
          if capabilities.availability == :available,
            do: mode.availability,
            else: capabilities.availability

        %{
          id: mode.id,
          dom_id: Base.url_encode64(mode.id, padding: false),
          label: mode.label,
          availability: availability
        }
      end)

    confirmation_required? = !!(effective && effective.confirmation_required?)

    message =
      permission_preview_message(
        capabilities,
        preview,
        effective,
        confirmation_required?,
        confirmed?
      )

    %{
      status: :ready,
      runner_label: runner_label_for(runner_id),
      provider_label: capabilities.provider_id,
      availability: capabilities.availability,
      options: Enum.map(available_modes, &{&1.label, &1.id}),
      display_only_modes: display_only_modes,
      effective: effective,
      prompt: if(effective, do: "Use default — #{effective.label}", else: "Choose permissions"),
      message: message,
      source: source_view(capabilities.source),
      confirmation_required?: confirmation_required?,
      launch_ready?:
        capabilities.availability == :available and not is_nil(effective) and
          (not confirmation_required? or confirmed?)
    }
  end

  defp permission_preview_message(capabilities, preview, effective, required?, confirmed?) do
    cond do
      capabilities.availability != :available ->
        availability_message(capabilities)

      match?({:error, _reason}, preview) ->
        selection_preview_error(preview)

      is_nil(effective) ->
        "No valid permission default is configured. Choose one of the available modes."

      required? and not confirmed? ->
        "Launch stays disabled until you confirm this mode's broader access."

      capabilities.source.kind == :curated ->
        "Live discovery was unavailable, so this runner is using its deliberate fallback catalog."

      true ->
        nil
    end
  end

  # Deliberate acknowledgement is bound to the server-verified operator
  # identity: a broader permission mode is launchable only when the signed
  # session principal that confirmed the preview is the same one submitting.
  defp validate_permission_confirmation(socket, policy, confirmed?, acknowledgement) do
    cond do
      SelectionPolicy.confirmation_required?(policy) and not confirmed? ->
        {:error, :permission_confirmation_required}

      SelectionPolicy.confirmation_required?(policy) and is_nil(acknowledgement) ->
        {:error, {:permission_acknowledgement_invalid, nil}}

      SelectionPolicy.confirmation_required?(policy) and
          acknowledged_by_other_operator?(socket) ->
        {:error, {:permission_acknowledgement_invalid, nil}}

      true ->
        :ok
    end
  end

  defp acknowledged_by_other_operator?(socket) do
    # Fail closed: without a verified operator identity (e.g. a mount that
    # skipped the auth hook) a broader-mode acknowledgement is never honored.
    case current_operator(socket) do
      nil -> true
      operator -> socket.assigns.permission_acknowledged_by != operator
    end
  end

  # Server-verified principal from the auth plug's signed session stamp.
  defp current_operator(socket), do: Map.get(socket.assigns, :current_operator)

  defp preview_acknowledgement(socket, {:ok, policy}) do
    checked? =
      confirmation_checked?(socket.assigns.form[:permission_mode_confirmation].value)

    if checked? and SelectionPolicy.confirmation_required?(policy) do
      project_id = socket.assigns.form[:project_id].value || "temporary"

      with {:ok, project} <- parse_project(project_id),
           {:ok, workspace} <-
             Workspaces.preview_new(socket.assigns.draft_session_id, project) do
        SelectionPolicy.permission_acknowledgement(policy, workspace)
      else
        {:error, _reason} -> nil
      end
    end
  end

  defp preview_acknowledgement(_socket, _preview), do: nil

  defp confirmation_checked?(value), do: value in [true, "true", "on", 1, "1"]

  defp filesystem_consequence(:none), do: "No filesystem access"
  defp filesystem_consequence(:read_only), do: "Read files without writing"
  defp filesystem_consequence(:workspace_write), do: "May write inside the workspace"
  defp filesystem_consequence(:unrestricted), do: "May access files beyond the workspace"
  defp filesystem_consequence(:provider_managed), do: "Controlled by this runner's own policy"
  defp filesystem_consequence(:unknown), do: "The runner did not describe filesystem access"

  defp command_consequence(:denied), do: "Command execution is denied"
  defp command_consequence(:prompt), do: "Guarded commands request approval"
  defp command_consequence(:allowed), do: "Commands may run without an approval prompt"
  defp command_consequence(:provider_managed), do: "Controlled by this runner's own policy"
  defp command_consequence(:unknown), do: "The runner did not describe command approval"

  defp network_consequence(:denied), do: "Network access is denied"
  defp network_consequence(:prompt), do: "Network access may request approval"
  defp network_consequence(:allowed), do: "Network access may occur without approval"
  defp network_consequence(:provider_managed), do: "Controlled by this runner's own policy"
  defp network_consequence(:unknown), do: "The runner did not describe network access"

  defp preview_message(%Capabilities{availability: :available} = capabilities, preview, effective) do
    cond do
      match?({:error, _reason}, preview) ->
        selection_preview_error(preview)

      is_nil(effective) ->
        "No valid default is configured. Choose one of the available models."

      capabilities.source.kind == :curated ->
        "Live discovery was unavailable, so this runner is using its deliberate fallback catalog."

      true ->
        nil
    end
  end

  defp preview_message(capabilities, _preview, _effective), do: availability_message(capabilities)

  defp selection_preview_error({:error, %SelectionError{message: message}}), do: message

  defp selection_preview_error({:error, _reason}),
    do: "The effective model could not be resolved."

  defp availability_message(%Capabilities{availability: :stale}),
    do:
      "This catalog is stale after a failed refresh. Its models are display-only until discovery succeeds."

  defp availability_message(%Capabilities{availability: :unknown, runner_id: "opencode"}),
    do:
      "OpenCode models are unknown. Start or connect the OpenCode server, then refresh this catalog."

  defp availability_message(%Capabilities{availability: :unknown}),
    do: "This runner has not provided a trustworthy model catalog yet. Refresh before launch."

  defp availability_message(%Capabilities{availability: :unavailable}),
    do: "This runner is unavailable on the server. Install or reconnect it, then refresh."

  defp availability_message(_capabilities), do: "No launchable model is available."

  defp source_view(source) do
    %{
      kind_label: source_kind_label(source.kind),
      version: source.version,
      observed_at: format_observed_at(source.observed_at),
      fallback?: source.kind == :curated
    }
  end

  defp source_kind_label(:discovered), do: "live discovery"
  defp source_kind_label(:configured), do: "configuration"
  defp source_kind_label(:provider_default), do: "provider default"
  defp source_kind_label(:curated), do: "curated"
  defp source_kind_label(:unknown), do: "unknown source"

  defp model_options(models) do
    if Enum.any?(models, & &1.metadata[:selection_kind]) do
      [
        {"Latest aliases", model_options_for_kind(models, :moving_alias)},
        {"Pinned versions", model_options_for_kind(models, :pinned_version)},
        {"Configured models", model_options_for_kind(models, :configured)},
        {"Other models",
         models
         |> Enum.reject(
           &(&1.metadata[:selection_kind] in [:moving_alias, :pinned_version, :configured])
         )
         |> Enum.map(&{&1.label, &1.id})}
      ]
      |> Enum.reject(fn {_label, options} -> options == [] end)
    else
      Enum.map(models, &{&1.label, &1.id})
    end
  end

  defp model_options_for_kind(models, kind) do
    models
    |> Enum.filter(&(&1.metadata[:selection_kind] == kind))
    |> Enum.map(&{&1.label, &1.id})
  end

  defp model_kind_label(:moving_alias), do: "Latest alias"
  defp model_kind_label(:pinned_version), do: "Pinned version"
  defp model_kind_label(:configured), do: "Configured model"
  defp model_kind_label(_kind), do: nil

  defp model_stability_note(:moving), do: "This alias may advance when Claude Code updates."
  defp model_stability_note(:pinned), do: "This exact model release stays fixed."

  defp model_stability_note(:provider_configured),
    do: "This exact value comes from local Claude Code configuration."

  defp model_stability_note(_stability), do: nil

  defp format_observed_at(nil), do: nil
  defp format_observed_at(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  defp selection_source_label(:session_override), do: "Session override"
  defp selection_source_label(:runner_default), do: "Runner default"
  defp selection_source_label(:harness_default), do: "Harness default"
  defp selection_source_label(:provider_default), do: "Provider default"

  defp runner_label_for(runner_id) do
    case Enum.find(Catalog.entries(), &(&1.id == runner_id)) do
      %{label: label} -> label
      nil -> "Unknown runner"
    end
  end

  defp model_load_error(socket, message) do
    socket
    |> assign(:model_capabilities, nil)
    |> assign(:model_launch_ready?, false)
    |> assign(:model_picker, %{
      status: :error,
      runner_label: runner_label_for(selected_runner_id(socket)),
      provider_label: nil,
      message: message
    })
    |> assign(:permission_picker, %{
      status: :error,
      runner_label: runner_label_for(selected_runner_id(socket)),
      provider_label: nil,
      message: message
    })
  end

  defp capability_error({:executable_not_found, _executable}),
    do: "The selected runner executable is not installed on the server."

  defp capability_error(_reason),
    do: "Capability discovery failed. Check the runner connection and try again."

  defp context_strategy_options("native"), do: ContextStrategy.options()
  defp context_strategy_options(_runner_id), do: [{"Full conversation", :full_conversation}]

  defp valid_native_context_strategy(nil, fallback), do: fallback

  defp valid_native_context_strategy(candidate, fallback) do
    case ContextStrategy.normalize(candidate) do
      {:ok, strategy} -> to_string(strategy)
      {:error, _reason} -> fallback
    end
  end

  defp context_strategy_help("native") do
    "Full conversation preserves the existing continuation behavior. Summary + working " <>
      "memory keeps the event log complete while compiling bounded native-runner input " <>
      "between completed user turns."
  end

  defp context_strategy_help(runner_id) do
    "#{runner_label_for(runner_id)} supports full conversation only. " <>
      "Summary + working memory is available with the Native runner."
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:sessions} />

      <section
        id="opencode-server"
        class="rounded-box border border-base-300 bg-base-100 p-4"
      >
        <div class="flex flex-wrap items-center gap-3">
          <div>
            <h2 class="text-sm font-semibold">OpenCode server</h2>
            <p class="mt-1 text-xs text-base-content/55">
              Required by the OpenCode runner · <code class="font-mono">{@opencode_server.url}</code>
            </p>
          </div>
          <span class={[
            "badge badge-sm ms-auto",
            @opencode_server.state == :owned && "badge-success",
            @opencode_server.state == :external && "badge-info",
            @opencode_server.state == :stopped && "badge-ghost"
          ]}>
            <%= case @opencode_server.state do %>
              <% :owned -> %>
                running · managed by Stateagent
              <% :external -> %>
                running · external
              <% :stopped -> %>
                stopped
            <% end %>
          </span>
          <button
            :if={@opencode_server.state == :stopped}
            id="start-opencode-server"
            type="button"
            phx-click="start_opencode_server"
            class="btn btn-primary btn-sm"
          >
            Start server
          </button>
          <button
            :if={@opencode_server.state == :owned}
            id="stop-opencode-server"
            type="button"
            phx-click="stop_opencode_server"
            class="btn btn-outline btn-error btn-sm"
          >
            Stop server
          </button>
        </div>
        <p :if={@opencode_server.state == :external} class="mt-3 text-xs text-base-content/55">
          Stateagent did not launch this process, so it will not offer to stop it.
        </p>
        <p :if={@opencode_server.state == :owned} class="mt-3 text-xs text-base-content/55">
          PID {@opencode_server.pid}. It also stops when Stateagent is shut down properly, but not after Ctrl-C.
        </p>
      </section>

      <.form
        for={@form}
        id="new-session-form"
        phx-change="session_setup_changed"
        phx-submit="start_session"
        class="space-y-3 rounded-box border border-base-300 bg-base-100 p-4"
      >
        <.file_mention_composer
          id="new-session-file-composer"
          composer="new-session"
          authority={file_mention_authority_from_form(@form)}
          mention={@file_mention}
          mentions_id="new-session-file-mentions"
          results_id="new-session-file-results"
          chooser_id="new-session-file-chooser"
        >
          <.input
            id="new-session-prompt"
            type="textarea"
            field={@form[:prompt]}
            label="New session"
            placeholder="Prompt for the agent — use @ to mention a project file…"
          />
        </.file_mention_composer>
        <.input
          type="select"
          field={@form[:runner]}
          label="Runner"
          options={@runner_options}
        />
        <div
          id="context-strategy-selector"
          class="rounded-box border border-base-300 bg-base-200/40 p-3"
        >
          <.input
            id="new-session-context-strategy"
            type="select"
            field={@form[:context_strategy]}
            label="Context strategy"
            aria-describedby="context-strategy-help"
            options={context_strategy_options(@form[:runner].value || "native")}
          />
          <p
            id="context-strategy-help"
            data-runner={@form[:runner].value || "native"}
            class="mt-2 text-xs text-base-content/55"
          >
            {context_strategy_help(@form[:runner].value || "native")}
          </p>
        </div>
        <div id="session-selection-choosers" class="grid min-w-0 gap-3 xl:grid-cols-2">
          <.model_chooser form={@form} picker={@model_picker} />
          <.permission_chooser form={@form} picker={@permission_picker} />
        </div>
        <div id="workspace-selector" class="rounded-box border border-base-300 bg-base-200/40 p-3">
          <.input
            type="select"
            field={@form[:project_id]}
            label="Workspace"
            options={@project_options}
          />
          <div class="mt-2 flex flex-wrap items-center justify-between gap-2 text-xs text-base-content/55">
            <span>Temporary creates a fresh <code class="font-mono">.tmp/&lt;session-id&gt;</code>
            directory.</span>
            <.link
              navigate={~p"/observatory/projects"}
              class="link link-hover font-medium text-primary"
            >Manage projects</.link>
          </div>
        </div>
        <div
          id="persona-pattern-selector"
          class="grid gap-3 rounded-box border border-base-300 bg-base-200/40 p-3 sm:grid-cols-2"
        >
          <.input
            type="select"
            id="new-session-persona"
            field={@form[:persona_id]}
            label="Persona (optional)"
            prompt="No persona — runner default"
            options={@persona_options}
          />
          <.input
            type="select"
            id="new-session-orchestration-pattern"
            field={@form[:orchestration_pattern]}
            label="Orchestration pattern"
            prompt="Default — autonomous delegator"
            options={orchestration_pattern_options()}
          />
          <p class="text-xs text-base-content/55 sm:col-span-2">
            The persona is snapshotted in full at start — later edits and deletes never rewrite a
            running session.
            <.link
              navigate={~p"/observatory/personas"}
              class="link link-hover font-medium text-primary"
            >Manage personas</.link>
          </p>
        </div>
        <details id="system-prompt-field">
          <summary class="cursor-pointer select-none text-xs font-medium text-base-content/60 transition-colors hover:text-base-content">
            System prompt (optional override)
          </summary>
          <div class="mt-2 space-y-1">
            <.input
              type="textarea"
              field={@form[:system]}
              placeholder="Leave empty to use the default, assembled at runtime…"
            />
            <p class="text-xs text-base-content/50">
              Empty means the default from
              <code class="font-mono">Stateagent.Agent.SystemPrompt</code>
              is assembled when the loop starts — see the exact text sent in the
              session's first <code class="font-mono">llm.request</code>
              raw payload.
              <.link
                navigate={~p"/observatory/guide" <> "#system-prompt"}
                class="link link-hover text-primary"
              >
                How it works
              </.link>
            </p>
          </div>
        </details>
        <div class="flex justify-end">
          <.button
            id="start-session-button"
            variant="primary"
            disabled={!@model_launch_ready?}
          >
            Start session
          </.button>
        </div>
      </.form>

      <div class="flex items-baseline justify-between">
        <h1 class="text-sm font-semibold uppercase tracking-wide text-base-content/70">
          Sessions
        </h1>
        <p class="text-xs text-base-content/50">
          derived entirely from the event log — nothing here is stored separately
        </p>
      </div>

      <div class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
        <table class="table table-sm" id="sessions">
          <thead>
            <tr class="text-xs uppercase tracking-wide text-base-content/60">
              <th>Session</th>
              <th>State</th>
              <th class="text-right">Events</th>
              <th class="text-right">Tokens in / out</th>
              <th>Started</th>
              <th>Last activity</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={summary <- @summaries}
              id={"session-#{summary.session_id}"}
              class="hover:bg-base-200/60 transition-colors"
            >
              <td>
                <.link
                  navigate={~p"/observatory/session/#{summary.session_id}"}
                  class="link link-hover font-mono text-primary"
                >
                  {summary.session_id}
                </.link>
              </td>
              <td>
                <div class="flex items-center gap-2">
                  <.state_badge state={display_state(summary.state, summary.alive?)} />
                  <span
                    :if={summary.alive?}
                    id={"live-#{summary.session_id}"}
                    class="badge badge-accent badge-outline badge-sm gap-1.5"
                    title="a session process is registered for this id"
                  >
                    <span class="size-1.5 rounded-full bg-current motion-safe:animate-pulse" /> live
                  </span>
                </div>
              </td>
              <td class="text-right tabular-nums">{summary.event_count}</td>
              <td class="text-right tabular-nums">
                {summary.input_tokens} / {summary.output_tokens}
              </td>
              <td class="whitespace-nowrap text-xs text-base-content/70">
                {format_datetime(summary.started_at)}
              </td>
              <td class="whitespace-nowrap text-xs text-base-content/70">
                {format_datetime(summary.last_event_at)}
              </td>
            </tr>
          </tbody>
        </table>
        <p
          :if={@summaries == []}
          id="no-sessions"
          class="p-8 text-center text-sm text-base-content/50"
        >
          No sessions yet — start one with the form above (or run <code class="font-mono">Stateagent.Agent.start_session/2</code>) and it will appear
          here live.
        </p>
      </div>
    </Layouts.app>
    """
  end
end
