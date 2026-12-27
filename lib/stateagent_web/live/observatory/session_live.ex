defmodule StateagentWeb.Observatory.SessionLive do
  @raw_page_limit 50
  @raw_retained_limit 200
  @raw_payload_cache_limit 10

  @moduledoc """
  Observatory session detail: three views of the same event list.

    * **Transcript** — a fold over the events (`Stateagent.Events.Transcript`)
    * **Raw** — every event verbatim, with its pretty-printed payload
    * **Stats** — token sums, turns, tool-call latency, duration

  The page renders purely from the event log, so for a finished session it
  is the replay. Live sessions update via the per-session PubSub topic; we
  subscribe *before* loading history and dedupe broadcasts against the
  loaded maximum persisted id. Every semantic view is folded **incrementally**
  (`StateagentWeb.Observatory.SessionState`): a broadcast event folds into
  the existing state instead of re-reading and re-folding the log — a
  detected id gap (batched token rows persisting between broadcasts) folds
  just the missed `id <= cursor` range (token rows excluded, riding the
  partial index, since deferred token broadcasts were folded live).

  Both event collections render as LiveView streams keyed on the stable
  `event_id` UUID — the identity shared by live broadcasts (whose persisted
  id is assigned later, at batched flush) and persisted rows — so a live
  token and its later persisted row are the same DOM node, not duplicates.

  For sessions with a running process (`Stateagent.Agent.alive?/1`) the
  page also carries the command paths of the harness — resolving a pending
  `permission.check` (Allow/Deny on the approval card), cancelling a
  running turn, sending the next message to an idle session, and closing
  it. All go through `Stateagent.Agent`; reading stays a pure fold.

  Raw presentation is a bounded persisted-id window; payloads render lazily
  (encoded server-side only when a row is expanded, cached for the most
  recent few), so opening the raw feed does not pretty-encode two hundred
  payloads per render. Token rows are hidden by default while their exact
  count remains visible; semantic views are derived from the complete log
  and do not retain that log in LiveView assigns.

  State vs. liveness: the badge state comes from the event log
  (`Sessions.state/1`), but whether commands are offered comes from the
  Registry. A session whose log says `:idle` but whose process is dead
  renders as `stale` with a Resume affordance instead of a message box —
  the two sources of truth are allowed to disagree and the UI says so.
  """

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components

  alias Stateagent.Agent
  alias Stateagent.Diagnostics
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Runner.OpenCode.Server, as: OpenCodeServer
  alias Stateagent.Workspaces.Files, as: WorkspaceFiles
  alias StateagentWeb.Observatory.SessionState

  @tabs %{"transcript" => :transcript, "raw" => :raw, "stats" => :stats}

  @impl true
  def mount(%{"id" => session_id}, _session, socket) do
    # Subscribe first, then load: anything emitted in between is delivered
    # as a broadcast and deduped against max_id in handle_info/2.
    if connected?(socket) do
      Events.subscribe_session(session_id)
      OpenCodeServer.subscribe()
    end

    events = Events.list_session(session_id)
    view_state = SessionState.init(session_id, events)
    page = raw_page(session_id, nil, false)

    {:ok,
     socket
     |> assign(session_id: session_id, page_title: session_id, tab: :transcript)
     |> assign(:session_pid, nil)
     |> assign(:opencode_server, OpenCodeServer.status())
     |> assign(:message_form, to_form(%{"text" => ""}, as: :message))
     |> assign(:file_mention, empty_file_mention())
     |> stream_configure(:raw_events, dom_id: &"raw-#{&1.event_id}")
     |> stream_configure(:transcript_items, dom_id: &"t-#{&1.event_id}")
     |> stream(:raw_events, page.events)
     |> stream(:transcript_items, SessionState.transcript_items(view_state))
     |> assign(
       raw_include_tokens?: false,
       raw_generation: 0,
       raw_pending: nil,
       raw_has_more?: page.has_more?,
       raw_next_cursor: page.next_cursor,
       raw_window: page.events,
       hidden_token_count: Enum.count(events, &(&1.type == "llm.token")),
       raw_payloads: %{},
       raw_payload_order: []
     )
     |> assign_view_state(view_state)}
  end

  @impl true
  def handle_event("set_tab", %{"tab" => tab}, socket) do
    tab = Map.get(@tabs, tab, :transcript)

    # A stream container entering the DOM carries only the inserts since the
    # last render — re-stream the full collection for the tab's collection.
    socket =
      case tab do
        :transcript ->
          stream(
            socket,
            :transcript_items,
            SessionState.transcript_items(socket.assigns.view_state),
            reset: true
          )

        :raw ->
          stream(socket, :raw_events, socket.assigns.raw_window, reset: true)

        :stats ->
          socket
      end

    {:noreply, assign(socket, :tab, tab)}
  end

  def handle_event("set_raw_filter", %{"tokens" => tokens}, socket) do
    include_tokens? = tokens == "show"
    generation = socket.assigns.raw_generation + 1
    page = raw_page(socket.assigns.session_id, nil, include_tokens?)

    {:noreply,
     socket
     |> stream(:raw_events, page.events, reset: true)
     |> assign(
       raw_include_tokens?: include_tokens?,
       raw_generation: generation,
       raw_pending: nil,
       raw_has_more?: page.has_more?,
       raw_next_cursor: page.next_cursor,
       raw_window: page.events,
       raw_payloads: %{},
       raw_payload_order: []
     )}
  end

  def handle_event("load_earlier_raw", _params, %{assigns: %{raw_pending: nil}} = socket) do
    session_id = socket.assigns.session_id

    request = %{
      ref: make_ref(),
      cursor: socket.assigns.raw_next_cursor,
      generation: socket.assigns.raw_generation,
      include_tokens?: socket.assigns.raw_include_tokens?
    }

    {:noreply,
     socket
     |> assign(:raw_pending, request)
     |> start_async({:raw_page, request}, fn ->
       raw_page(session_id, request.cursor, request.include_tokens?)
     end)}
  end

  def handle_event("load_earlier_raw", _params, socket), do: {:noreply, socket}

  def handle_event("expand_raw", %{"event_id" => event_id}, socket) do
    %{raw_payloads: payloads, raw_payload_order: order} = socket.assigns

    if Map.has_key?(payloads, event_id) do
      {:noreply, socket}
    else
      socket.assigns.raw_window
      |> Enum.find(&(&1.event_id == event_id))
      |> case do
        nil ->
          {:noreply, socket}

        event ->
          {payloads, order} =
            cache_payload(payloads, order, event_id, payload_json(event.payload))

          # Streamed item bodies only re-render when the item is re-streamed.
          {:noreply,
           socket
           |> assign(raw_payloads: payloads, raw_payload_order: order)
           |> stream_insert(:raw_events, event)}
      end
    end
  end

  def handle_event("decide", %{"id" => event_id, "decision" => decision}, socket) do
    decision = if decision == "allow", do: :allow, else: :deny

    case Agent.decide(socket.assigns.session_id, event_id, decision) do
      :ok ->
        {:noreply, socket}

      {:error, :not_pending} ->
        {:noreply, put_flash(socket, :error, "That request is no longer waiting for a decision.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not record decision"))}
    end
  end

  def handle_event("cancel", _params, socket) do
    case Agent.cancel(socket.assigns.session_id) do
      :ok ->
        {:noreply, socket |> await_session_exit() |> assign_alive()}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not cancel session"))}
    end
  end

  def handle_event("cancel_delegation", %{"delegation_id" => delegation_id}, socket) do
    opts =
      case Map.get(socket.assigns, :current_operator) do
        nil -> []
        operator -> [provenance: Events.provenance(:user, operator)]
      end

    case Stateagent.Delegation.Lifecycle.cancel(socket.assigns.session_id, delegation_id, opts) do
      {:ok, _child} ->
        {:noreply, socket}

      {:error, :not_found} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "This delegated run is no longer live; its event history remains available."
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           Diagnostics.format_error(reason, "Could not cancel delegated run")
         )}
    end
  end

  def handle_event("decide_delegation", params, socket) do
    delegation_id = params["delegation_id"]

    with {:ok, decision, selection} <- delegation_decision(params),
         {:ok, _child} <-
           Stateagent.Delegation.Lifecycle.decide(
             socket.assigns.session_id,
             delegation_id,
             decision,
             selection,
             workspace: socket.assigns.workspace_view.workspace
           ) do
      {:noreply, put_flash(socket, :info, "Delegation decision recorded.")}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, delegation_decision_error(reason))}
    end
  end

  # Bound to the server-verified operator and to the exact request on the card;
  # the lifecycle refuses a missing operator and any other request.
  def handle_event("acknowledge_delegation", params, socket) do
    decision = if params["decision"] == "approve", do: :approve, else: :reject

    case Stateagent.Delegation.Lifecycle.acknowledge(
           socket.assigns.session_id,
           params["delegation_id"],
           params["event_id"],
           decision,
           Map.get(socket.assigns, :current_operator)
         ) do
      {:ok, %{status: :awaiting_acknowledgement}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The workspace or permissions changed, so nothing started. Review the new request."
         )}

      {:ok, _child} ->
        {:noreply, put_flash(socket, :info, "Delegation decision recorded.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, delegation_decision_error(reason))}
    end
  end

  def handle_event("close", _params, socket) do
    case Agent.close(socket.assigns.session_id) do
      :ok ->
        {:noreply, socket |> await_session_exit() |> assign_alive()}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not close session"))}
    end
  end

  def handle_event("send_message", %{"message" => %{"text" => text}}, socket) do
    case String.trim(text) do
      "" ->
        {:noreply, put_flash(socket, :error, "Message cannot be empty.")}

      trimmed ->
        case Agent.send_message(socket.assigns.session_id, trimmed) do
          :ok ->
            {:noreply,
             socket
             |> assign(:message_form, to_form(%{"text" => ""}, as: :message))
             |> clear_file_mention()}

          {:error, reason} ->
            {:noreply,
             put_flash(socket, :error, Diagnostics.format_error(reason, "Could not send message"))}
        end
    end
  end

  def handle_event("file_mention_query", params, socket),
    do: start_file_mention_search(params, socket, false)

  def handle_event("file_mention_browse", params, socket),
    do: start_file_mention_search(params, socket, true)

  def handle_event("file_mention_dismiss", %{"composer" => "message"}, socket),
    do: {:noreply, clear_file_mention(socket)}

  def handle_event("file_mention_dismiss", _params, socket), do: {:noreply, socket}

  def handle_event("resume", _params, socket) do
    case Agent.resume_session(socket.assigns.session_id) do
      {:ok, _session_id} ->
        {:noreply, assign_alive(socket)}

      {:error, :not_resumable} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "This session cannot be resumed: its event log does not hold a conversation its runner can continue."
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not resume session"))}
    end
  end

  def handle_event("extend_turn", %{"rounds" => rounds}, socket) do
    with {additional_rounds, ""} <- Integer.parse(rounds),
         :ok <- Agent.extend_turn(socket.assigns.session_id, additional_rounds) do
      {:noreply, socket}
    else
      :error ->
        {:noreply, put_flash(socket, :error, "Invalid round extension.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not extend turn"))}

      {_rounds, _remainder} ->
        {:noreply, put_flash(socket, :error, "Invalid round extension.")}
    end
  end

  @impl true
  def handle_info({:stateagent_event, %Event{} = event}, socket) do
    if stale?(event, socket.assigns.max_id) do
      {:noreply, socket}
    else
      {events, view_state, changes} = fold_broadcast(socket, event)

      {:noreply,
       socket
       |> assign_view_state(view_state)
       |> bump_hidden_token_count(events)
       |> mirror_transcript(changes)
       |> maybe_append_raw(events)}
    end
  end

  def handle_info({:opencode_server, status}, socket) do
    {:noreply, assign(socket, :opencode_server, status)}
  end

  # The session process is gone, whatever its last event said.
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket),
    do: {:noreply, socket |> assign_alive() |> sync_file_mention()}

  @impl true
  def handle_async({:raw_page, request}, {:ok, page}, socket) do
    if socket.assigns.raw_pending == request and
         socket.assigns.raw_generation == request.generation and
         socket.assigns.raw_next_cursor == request.cursor and
         socket.assigns.raw_include_tokens? == request.include_tokens? do
      {:noreply, prepend_raw_page(socket, page)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:raw_page, request}, {:exit, _reason}, socket) do
    if socket.assigns.raw_pending == request do
      {:noreply, assign(socket, :raw_pending, nil)}
    else
      {:noreply, socket}
    end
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

  defp stale?(%Event{id: nil}, _max_id), do: false
  defp stale?(%Event{id: id}, max_id), do: max_id && id <= max_id

  defp fold_broadcast(socket, event) do
    max_id = socket.assigns.max_id

    # A broadcast announcing a cursor beyond the next expected id means rows
    # persisted between broadcasts (batched token flushes, reordered
    # publishers): fold the missed `id <= cursor` range — token rows
    # excluded (deferred token broadcasts were folded live) so the query
    # rides the non-token partial index.
    missed =
      if event.id && max_id && event.id > max_id + 1 do
        Events.list_session_range(socket.assigns.session_id,
          after_id: max_id,
          upto_id: event.id,
          exclude_tokens: true
        )
      else
        []
      end

    events = if Enum.any?(missed, &(&1.id == event.id)), do: missed, else: missed ++ [event]
    {view_state, changes} = SessionState.apply_events(socket.assigns.view_state, events)
    {events, view_state, changes}
  end

  defp assign_view_state(socket, view_state) do
    socket
    |> assign(:view_state, view_state)
    |> assign(
      has_events?: view_state.has_events?,
      max_id: view_state.max_id,
      active_runner: view_state.active_runner,
      selection_view: SessionState.selection_view(view_state),
      persona_view: SessionState.persona_view(view_state),
      delegation_view: view_state.delegation,
      workspace_view: view_state.workspace_view,
      stats: view_state.stats,
      state: SessionState.state(view_state),
      round_pause: view_state.round_pause
    )
    |> assign_alive()
    |> sync_file_mention()
  end

  # A session records its last event before its process exits, so reading the
  # registry on events alone can leave an ended session shown as live. The
  # monitor brings the page back here once the process is gone.
  defp assign_alive(socket) do
    pid = Agent.whereis(socket.assigns.session_id)

    if pid && pid != socket.assigns.session_pid && connected?(socket), do: Process.monitor(pid)

    assign(socket, alive?: pid != nil, session_pid: pid || socket.assigns.session_pid)
  end

  @session_exit_timeout_ms 1_000

  # Close and cancel reply just before the process exits.
  defp await_session_exit(socket) do
    if pid = Agent.whereis(socket.assigns.session_id) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        @session_exit_timeout_ms -> Process.demonitor(ref, [:flush])
      end
    end

    socket
  end

  defp sync_file_mention(socket) do
    case file_mention_workspace(socket) do
      {:ok, _workspace} -> socket
      {:error, :unavailable} -> clear_file_mention(socket)
    end
  end

  defp bump_hidden_token_count(socket, events) do
    if socket.assigns.raw_include_tokens? do
      socket
    else
      hidden = Enum.count(events, &(&1.type == "llm.token"))
      update(socket, :hidden_token_count, &(&1 + hidden))
    end
  end

  # Mirror the fold's transcript changes into the LiveView stream: inserts
  # append at the end by default; the hoisted turn divider inserts at its
  # chronological index; updates patch the existing dom id in place.
  defp mirror_transcript(socket, []), do: socket

  defp mirror_transcript(socket, changes) do
    count = length(socket.assigns.view_state.transcript_items)

    Enum.reduce(changes, socket, fn
      {:insert, index, item}, socket ->
        if index == count - 1 do
          stream_insert(socket, :transcript_items, item)
        else
          stream_insert(socket, :transcript_items, item, at: index)
        end

      {:update, _index, item}, socket ->
        stream_insert(socket, :transcript_items, item)
    end)
  end

  defp start_file_mention_search(
         %{
           "composer" => "message",
           "authority" => authority,
           "query" => query,
           "generation" => generation
         },
         socket,
         browse?
       )
       when is_binary(query) and is_integer(generation) do
    with {:ok, workspace} <- file_mention_workspace(socket),
         true <- authority == file_mention_authority(socket) do
      request = %{
        composer: "message",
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
         WorkspaceFiles.search(workspace.path, query, browse?: browse?)
       end)}
    else
      _unavailable -> {:noreply, clear_file_mention(socket)}
    end
  end

  defp start_file_mention_search(_params, socket, _browse?),
    do: {:noreply, clear_file_mention(socket)}

  defp file_mention_workspace(socket) do
    workspace = socket.assigns.workspace_view.workspace

    if (socket.assigns.alive? and socket.assigns.state == :idle and workspace) &&
         workspace.kind == :project do
      {:ok, workspace}
    else
      {:error, :unavailable}
    end
  end

  defp file_mention_authority(socket) do
    case file_mention_workspace(socket) do
      {:ok, workspace} -> "#{socket.assigns.session_id}:#{workspace.project_id}"
      {:error, :unavailable} -> nil
    end
  end

  defp file_mention_authority_from_assigns(assigns) do
    workspace = assigns.workspace_view.workspace

    if (assigns.alive? and assigns.state == :idle and workspace) && workspace.kind == :project,
      do: "#{assigns.session_id}:#{workspace.project_id}",
      else: nil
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

  defp raw_page(session_id, cursor, include_tokens?) do
    Events.page_session(session_id,
      before_id: cursor,
      include_tokens: include_tokens?,
      limit: @raw_page_limit
    )
  end

  # Live raw-feed appends: skipped while tokens are hidden; each appended
  # event updates in place when its dom id (event_id) is already streamed,
  # and the shadow window trims to the retained limit.
  defp maybe_append_raw(socket, []), do: socket

  defp maybe_append_raw(socket, events) do
    visible = Enum.filter(events, &visible_raw?(socket, &1))

    case trim_raw_window(socket.assigns.raw_window, visible) do
      {window, []} ->
        socket
        |> assign(:raw_window, window)
        |> append_raw_stream(visible)

      {window, trimmed} ->
        socket
        |> assign(:raw_window, window)
        |> append_raw_stream(visible)
        |> trim_raw_stream(trimmed)
    end
  end

  defp visible_raw?(socket, %Event{type: "llm.token"}),
    do: socket.assigns.raw_include_tokens?

  defp visible_raw?(_socket, %Event{}), do: true

  defp trim_raw_window(window, visible) do
    kept = Enum.take(window ++ visible, -@raw_retained_limit)
    {kept, window -- kept}
  end

  defp append_raw_stream(socket, events) do
    Enum.reduce(events, socket, fn event, socket ->
      stream_insert(socket, :raw_events, event)
    end)
  end

  defp trim_raw_stream(socket, trimmed) do
    Enum.reduce(trimmed, socket, fn event, socket ->
      stream_delete(socket, :raw_events, event)
    end)
  end

  defp prepend_raw_page(socket, page) do
    window =
      Enum.take(page.events ++ socket.assigns.raw_window, -@raw_retained_limit)

    socket =
      Enum.reduce(Enum.reverse(page.events), socket, fn event, socket ->
        stream_insert(socket, :raw_events, event, at: 0)
      end)

    assign(socket,
      raw_pending: nil,
      raw_window: window,
      raw_has_more?: page.has_more? and length(window) < @raw_retained_limit,
      raw_next_cursor: page.next_cursor
    )
  end

  defp cache_payload(payloads, order, event_id, payload) do
    order = order ++ [event_id]
    payloads = Map.put(payloads, event_id, payload)

    if length(order) > @raw_payload_cache_limit do
      [evicted | order] = order
      {Map.delete(payloads, evicted), order}
    else
      {payloads, order}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav />

      <header class="flex flex-wrap items-center gap-3">
        <h1 class="font-mono text-lg font-semibold">{@session_id}</h1>
        <.state_badge :if={@has_events?} state={display_state(@state, @alive?)} />
        <.actor_badge id="active-runner" actor={@active_runner} />
        <.actor_badge id="enclosing-harness" actor={%{"type" => "harness", "id" => "stateagent"}} />
        <span
          :if={@alive?}
          id="session-live"
          class="badge badge-accent badge-outline badge-sm gap-1.5"
          title="a session process is registered for this id"
        >
          <span class="size-1.5 rounded-full bg-current motion-safe:animate-pulse" /> live
        </span>
        <button
          :if={@alive? and @state == :running}
          id="cancel-session"
          phx-click="cancel"
          class="btn btn-outline btn-error btn-xs"
        >
          Cancel
        </button>
        <button
          :if={@alive? and @state in [:idle, :paused]}
          id="close-session"
          phx-click="close"
          class="btn btn-outline btn-xs"
        >
          Close
        </button>
        <button
          :if={!@alive? and @state in [:idle, :ended]}
          id="resume-session"
          phx-click="resume"
          class="btn btn-outline btn-accent btn-xs"
          title="rebuild the message history from the event log and restart the session process under this id"
        >
          Resume
        </button>
        <span :if={@has_events?} class="text-xs text-base-content/50">
          {@stats.event_count} events · {@stats.turns} turns · {format_duration(@stats.duration_ms)}
        </span>
        <span class="ms-auto text-xs text-base-content/40">
          rendered from the event log — a finished session's page is its replay
        </span>
        <.guide_hint anchor="loop" label="how the loop works" />
      </header>

      <section
        :if={@workspace_view.workspace || @workspace_view.failure}
        id="workspace-summary"
        class="rounded-box border border-base-300 bg-base-100 p-4"
      >
        <div :if={@workspace_view.workspace} class="flex flex-col gap-3 sm:flex-row sm:items-center">
          <div class="flex size-10 shrink-0 items-center justify-center rounded-xl bg-primary/10 text-primary">
            <.icon
              name={
                if(@workspace_view.workspace.kind == :project,
                  do: "hero-folder",
                  else: "hero-square-3-stack-3d"
                )
              }
              class="size-5"
            />
          </div>
          <div class="min-w-0 flex-1">
            <div class="flex flex-wrap items-center gap-2">
              <h2 class="text-sm font-semibold">Effective workspace</h2>
              <span id="workspace-kind" class="badge badge-outline badge-sm">{@workspace_view.workspace.kind}</span>
              <span
                :if={@workspace_view.restored?}
                id="workspace-restored"
                class="badge badge-accent badge-sm"
              >restored from event log</span>
            </div>
            <p id="workspace-path" class="mt-1 break-all font-mono text-xs text-base-content/60">
              {@workspace_view.workspace.path}
            </p>
          </div>
          <div :if={@workspace_view.workspace.project_id} id="workspace-project" class="sm:text-right">
            <p class="text-[10px] font-semibold uppercase tracking-wide text-base-content/45">
              Project
            </p>
            <p class="text-sm font-medium">
              {if(@workspace_view.project,
                do: @workspace_view.project.name,
                else: "Project ##{@workspace_view.workspace.project_id} (deleted)"
              )}
            </p>
          </div>
        </div>

        <div
          :if={@workspace_view.failure}
          id="workspace-failure"
          class={["flex gap-3", @workspace_view.workspace && "mt-4 border-t border-base-300 pt-4"]}
        >
          <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0 text-error" />
          <div>
            <h2 class="text-sm font-semibold text-error">Workspace resolution failed</h2>
            <p class="mt-1 text-sm text-base-content/75">
              {@workspace_view.failure.payload["message"]}
            </p>
            <p class="mt-1 font-mono text-xs text-base-content/50">
              {@workspace_view.failure.payload["code"]}
            </p>
          </div>
        </div>

        <p class="mt-3 text-xs text-base-content/50">
          Identity is folded from <code class="font-mono">workspace.resolved</code>; the directory is a cwd boundary, not a filesystem sandbox.
          <.guide_hint anchor="workspaces" label="workspace and restoration model" />
        </p>
      </section>

      <section
        :if={@selection_view}
        id="session-model-selection"
        class="rounded-2xl border border-base-300 bg-base-100 p-4 shadow-sm"
        aria-labelledby="session-model-title"
      >
        <%= if @selection_view.state == :resolved do %>
          <div class="grid gap-3 lg:grid-cols-2">
            <div class="flex min-w-0 gap-3 rounded-xl border border-primary/15 bg-primary/5 p-3">
              <div class="flex size-9 shrink-0 items-center justify-center rounded-xl bg-primary/10 text-primary">
                <.icon name="hero-cpu-chip" class="size-5" />
              </div>
              <div class="min-w-0 flex-1">
                <div class="flex flex-wrap items-center gap-2">
                  <h2 id="session-model-title" class="text-sm font-semibold">Effective model</h2>
                  <span
                    :if={@selection_view.source}
                    id="session-model-source"
                    class="rounded-full border border-primary/20 bg-base-100 px-2 py-0.5 text-[11px] font-semibold text-primary"
                  >
                    {selection_source_label(@selection_view.source)}
                  </span>
                </div>
                <p
                  :if={@selection_view.effective_id}
                  id="session-effective-model-id"
                  class="mt-1 break-all font-mono text-xs text-base-content/65"
                >
                  {@selection_view.effective_id}
                </p>
                <p
                  :if={!@selection_view.effective_id}
                  id="session-effective-model-provider-managed"
                  class="mt-1 text-xs text-base-content/60"
                >
                  Provider managed; no public model ID was persisted.
                </p>
                <div :if={@selection_view.requested_id} class="mt-3">
                  <p class="text-[10px] font-semibold uppercase tracking-wide text-base-content/45">
                    Requested override
                  </p>
                  <p id="session-requested-model-id" class="mt-1 break-all font-mono text-xs">
                    {@selection_view.requested_id}
                  </p>
                </div>
              </div>
            </div>

            <div
              id="session-permission-selection"
              class="flex min-w-0 gap-3 rounded-xl border border-warning/20 bg-warning/5 p-3"
            >
              <div class="flex size-9 shrink-0 items-center justify-center rounded-xl bg-warning/10 text-warning">
                <.icon name="hero-shield-check" class="size-5" />
              </div>
              <div class="min-w-0 flex-1">
                <div class="flex flex-wrap items-center gap-2">
                  <h2 class="text-sm font-semibold">Effective permissions</h2>
                  <span
                    :if={@selection_view.permission_source}
                    id="session-permission-source"
                    class="rounded-full border border-warning/25 bg-base-100 px-2 py-0.5 text-[11px] font-semibold text-warning"
                  >
                    {selection_source_label(@selection_view.permission_source)}
                  </span>
                </div>
                <p
                  :if={@selection_view.permission_effective_id}
                  id="session-effective-permission-id"
                  class="mt-1 break-all font-mono text-xs text-base-content/65"
                >
                  {@selection_view.permission_effective_id}
                </p>
                <p
                  :if={!@selection_view.permission_effective_id}
                  id="session-effective-permission-provider-managed"
                  class="mt-1 text-xs text-base-content/60"
                >
                  Provider managed; no public permission-mode ID was persisted.
                </p>
                <div :if={@selection_view.permission_requested_id} class="mt-3">
                  <p class="text-[10px] font-semibold uppercase tracking-wide text-base-content/45">
                    Requested override
                  </p>
                  <p id="session-requested-permission-id" class="mt-1 break-all font-mono text-xs">
                    {@selection_view.permission_requested_id}
                  </p>
                </div>
              </div>
            </div>
          </div>
          <p class="mt-3 text-xs text-base-content/50">
            These selections are immutable for the session and were restored from
            <code class="font-mono">session.started</code>
            without capability discovery or mutable-default lookup.
            <.guide_hint anchor="model-selection" label="selection precedence" />
          </p>
        <% else %>
          <div id="session-model-selection-invalid" class="flex gap-2 text-sm text-error">
            <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0" />
            The persisted model-and-permission selection snapshot is invalid and cannot be presented safely.
          </div>
        <% end %>
      </section>

      <section
        :if={@persona_view}
        id="session-persona"
        class="rounded-2xl border border-base-300 bg-base-100 p-4 shadow-sm"
        aria-labelledby="session-persona-title"
      >
        <div class="flex flex-wrap items-center gap-2">
          <.icon name="hero-user-circle" class="size-5 text-primary" />
          <h2 id="session-persona-title" class="text-sm font-semibold">Persona &amp; pattern</h2>
          <span id="session-orchestration-pattern" class="badge badge-outline badge-sm">
            {orchestration_pattern_label(@persona_view.orchestration_pattern)}
          </span>
          <span
            :if={@persona_view.persona}
            id="session-persona-name"
            class="badge badge-sm badge-primary"
          >
            {@persona_view.persona["name"]}
          </span>
          <span
            :if={!@persona_view.persona}
            id="session-persona-none"
            class="text-xs text-base-content/55"
          >
            no persona — runner default
          </span>
          <span class="ms-auto text-xs text-base-content/45">
            resolved at session start, replay-exact from
            <code class="font-mono">session.started</code>
          </span>
        </div>
        <div :if={@persona_view.persona} class="mt-3 space-y-2">
          <p
            :if={@persona_view.persona["description"]}
            id="session-persona-description"
            class="text-xs leading-relaxed text-base-content/70"
          >
            {@persona_view.persona["description"]}
          </p>
          <div class="flex flex-wrap items-center gap-2 text-[11px] text-base-content/55">
            <span
              id="session-persona-composition"
              class="rounded-full border border-primary/20 bg-base-100 px-2 py-0.5 font-semibold text-primary"
            >
              composition: {@persona_view.persona["composition"]}
            </span>
            <span :if={@persona_view.persona["permission_mode_id"]}>
              permission mode: {@persona_view.persona["permission_mode_id"]}
            </span>
            <span :if={@persona_view.persona["tool_allowlist"] != []}>
              tool allowlist: {Enum.join(@persona_view.persona["tool_allowlist"], ", ")}
            </span>
          </div>
          <details id="session-persona-prompt">
            <summary class="cursor-pointer select-none text-xs font-medium text-base-content/60 transition-colors hover:text-base-content">
              Snapshotted prompt (full text)
            </summary>
            <pre class="mt-2 max-h-64 overflow-y-auto whitespace-pre-wrap break-words rounded-lg border border-base-300 bg-base-200/40 p-3 font-mono text-xs leading-relaxed">{@persona_view.persona["prompt"]}</pre>
          </details>
        </div>
      </section>

      <div
        :if={@active_runner["id"] == "opencode"}
        id="opencode-server-notice"
        class="flex flex-wrap items-center gap-3 rounded-box border border-info/30 bg-info/10 px-4 py-3 text-sm"
      >
        <.icon name="hero-command-line" class="size-4 text-info" />
        <span>
          OpenCode server:
          <strong>
            <%= case @opencode_server.state do %>
              <% :owned -> %>
                running, managed by Stateagent (PID {@opencode_server.pid})
              <% :external -> %>
                running externally
              <% :stopped -> %>
                stopped
            <% end %>
          </strong>
        </span>
        <.link
          navigate={~p"/observatory" <> "#opencode-server"}
          class="link link-hover ms-auto font-medium text-info"
        >
          Manage server
        </.link>
      </div>

      <section
        :if={map_size(@delegation_view.delegations) > 0}
        id="delegation-tree"
        class="rounded-2xl border border-base-300 bg-base-100 p-4 shadow-sm"
        aria-labelledby="delegation-tree-title"
      >
        <div class="flex flex-wrap items-center gap-2">
          <div>
            <h2 id="delegation-tree-title" class="text-sm font-semibold">Delegated runs</h2>
            <p class="mt-0.5 text-xs text-base-content/55">
              Routing and lifecycle are reconstructed from delegation events; live controls use the lifecycle boundary.
            </p>
          </div>
          <.link
            id="delegation-policy-link"
            navigate={~p"/observatory/delegation"}
            class="btn btn-ghost btn-xs ms-auto"
          >
            Routing preferences
          </.link>
        </div>

        <ol class="mt-4 space-y-3" aria-label="Delegated run tree">
          <li
            :for={{id, node} <- Enum.sort_by(@delegation_view.delegations, fn {id, _node} -> id end)}
            id={"delegation-node-#{id}"}
            class={node.parent_delegation_id && "ms-5 border-l-2 border-primary/20 pl-3"}
          >
            <div class="rounded-xl border border-base-300 bg-base-200/30 p-3">
              <div class="flex flex-wrap items-center gap-2">
                <span class="font-mono text-xs font-semibold">{id}</span>
                <span id={"delegation-status-#{id}"} class="badge badge-outline badge-sm">{node.status}</span>
                <span
                  :if={node.child["harness_id"]}
                  id={"delegation-effective-harness-#{id}"}
                  class="badge badge-primary badge-sm"
                >
                  {node.child["harness_id"]}
                </span>
                <span
                  :if={node.child["model_id"]}
                  id={"delegation-effective-model-#{id}"}
                  class="font-mono text-xs text-base-content/60"
                >
                  {node.child["model_id"]}
                </span>
                <button
                  :if={node.status in [:selected, :decided, :awaiting_acknowledgement, :running]}
                  id={"cancel-delegation-#{id}"}
                  phx-click="cancel_delegation"
                  phx-value-delegation_id={id}
                  class="btn btn-outline btn-error btn-xs ms-auto"
                >
                  Cancel
                </button>
              </div>
              <p
                :if={node.requested["objective"]}
                id={"delegation-objective-#{id}"}
                class="mt-2 text-sm text-base-content/75"
              >
                {node.requested["objective"]}
              </p>
              <p
                :if={node.selection}
                id={"delegation-rationale-#{id}"}
                class="mt-2 text-xs text-base-content/60"
              >
                {delegation_rationale(node.selection["rationale"])}
              </p>
              <p
                :if={node.decision}
                id={"delegation-decision-#{id}"}
                class="mt-2 text-xs text-base-content/60"
              >
                Operator decision: {inspect(node.decision)}
              </p>
              <div
                :if={node.status == :selected && node.selection["outcome"] == "ask_first"}
                id={"delegation-decision-actions-#{id}"}
                class="mt-3 rounded-lg border border-warning/30 bg-warning/5 p-3"
                role="group"
                aria-label={"Choose a harness for delegation #{id}"}
              >
                <p class="text-xs font-medium">Operator decision required</p>
                <div class="mt-2 flex flex-wrap gap-2">
                  <button
                    :for={
                      candidate <- Enum.filter(node.candidates, &(&1["eligible?"] in [true, "true"]))
                    }
                    id={"approve-delegation-#{id}-#{candidate_dom_id(candidate)}"}
                    phx-click="decide_delegation"
                    phx-value-delegation_id={id}
                    phx-value-decision="approve"
                    phx-value-harness_id={candidate["harness_id"]}
                    phx-value-model_id={candidate["model_id"] || ""}
                    phx-value-permission_mode_id={candidate["permission_mode_id"] || ""}
                    class="btn btn-primary btn-xs"
                  >
                    Approve {candidate["harness_id"]}{if(candidate["model_id"],
                      do: ":#{candidate["model_id"]}"
                    )}{if(candidate["permission_mode_id"],
                      do: " · #{candidate["permission_mode_id"]}"
                    )}
                  </button>
                  <button
                    id={"reject-delegation-#{id}"}
                    phx-click="decide_delegation"
                    phx-value-delegation_id={id}
                    phx-value-decision="reject"
                    class="btn btn-outline btn-error btn-xs"
                  >
                    Reject
                  </button>
                </div>
              </div>
              <div
                :if={node.status == :awaiting_acknowledgement}
                id={"delegation-acknowledgement-#{id}"}
                class="mt-3 rounded-lg border border-warning/30 bg-warning/5 p-3"
                role="group"
                aria-label={"Approve permissions for delegation #{id}"}
              >
                <p class="text-xs font-medium">
                  Approve this agent's access? It has not started.
                </p>
                <dl class="mt-2 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 text-xs">
                  <%= for {label, value} <- acknowledgement_rows(node) do %>
                    <dt class="text-base-content/60">{label}</dt>
                    <dd class="whitespace-pre-wrap break-words">{value}</dd>
                  <% end %>
                </dl>
                <div class="mt-3 flex flex-wrap gap-2">
                  <button
                    id={"acknowledge-delegation-#{id}"}
                    phx-click="acknowledge_delegation"
                    phx-value-delegation_id={id}
                    phx-value-event_id={node.acknowledgement.event_id}
                    phx-value-decision="approve"
                    phx-disable-with="Starting…"
                    class="btn btn-primary btn-xs"
                  >
                    Approve and start
                  </button>
                  <button
                    id={"decline-delegation-#{id}"}
                    phx-click="acknowledge_delegation"
                    phx-value-delegation_id={id}
                    phx-value-event_id={node.acknowledgement.event_id}
                    phx-value-decision="reject"
                    class="btn btn-outline btn-error btn-xs"
                  >
                    Reject
                  </button>
                </div>
              </div>
              <div
                :if={node.candidates != []}
                id={"delegation-candidates-#{id}"}
                class="mt-3 flex flex-wrap gap-2"
              >
                <span
                  :for={candidate <- node.candidates}
                  class={[
                    "rounded-full border px-2 py-0.5 font-mono text-[11px]",
                    candidate["eligible?"] in [true, "true"] &&
                      "border-success/30 bg-success/10 text-success",
                    candidate["eligible?"] not in [true, "true"] &&
                      "border-base-300 text-base-content/45 line-through"
                  ]}
                >
                  {candidate["harness_id"]}{if(candidate["model_id"], do: ":#{candidate["model_id"]}")}{if(
                    candidate["permission_mode_id"],
                    do: " · #{candidate["permission_mode_id"]}"
                  )}
                </span>
              </div>
              <p
                :if={node.lifecycle != []}
                id={"delegation-result-#{id}"}
                class="mt-3 text-xs text-base-content/60"
              >
                {delegation_result(List.last(node.lifecycle))}
              </p>
              <p
                :if={delegation_workspace_lineage(node.lifecycle)}
                id={"delegation-workspace-#{id}"}
                class="mt-2 break-all font-mono text-[11px] text-base-content/50"
              >
                {delegation_workspace_lineage(node.lifecycle)}
              </p>
            </div>
          </li>
        </ol>
        <p class="mt-3 text-xs text-base-content/50">
          <.guide_hint anchor="delegation" label="routing and delegation" />
        </p>
      </section>

      <div role="tablist" id="session-tabs" class="tabs tabs-box w-fit">
        <button
          :for={
            {label, key, param} <- [
              {"Transcript", :transcript, "transcript"},
              {"Raw events", :raw, "raw"},
              {"Stats", :stats, "stats"}
            ]
          }
          type="button"
          role="tab"
          id={"tab-#{param}"}
          class={["tab", @tab == key && "tab-active"]}
          phx-click="set_tab"
          phx-value-tab={param}
        >
          {label}
        </button>
      </div>

      <p
        :if={!@has_events?}
        id="no-events"
        class="rounded-box border border-base-300 p-8 text-center text-sm text-base-content/50"
      >
        No events for this session (yet). If it starts emitting, they will stream in live.
      </p>

      <%= case @tab do %>
        <% :transcript -> %>
          <div
            id="transcript"
            phx-update="stream"
            phx-hook=".LiveEdge"
            data-live-edge-id={@max_id}
            class="max-h-[70vh] space-y-3 overflow-y-auto overscroll-contain scroll-smooth pe-1"
          >
            <div :for={{dom_id, item} <- @streams.transcript_items} id={dom_id}>
              <%= case item.kind do %>
                <% :turn -> %>
                  <div
                    id={"turn-divider-#{item.turn}"}
                    class="turn-divider divider my-1 text-[11px] uppercase tracking-wide text-base-content/40"
                  >
                    turn {item.turn}
                  </div>
                <% :resumed -> %>
                  <div class="divider my-1 text-[11px] uppercase tracking-wide text-accent">
                    session resumed — history rebuilt from the event log
                  </div>
                <% :paused -> %>
                  <div class="flex items-center gap-2 rounded-box border border-warning/40 bg-warning/10 px-4 py-3 text-xs text-warning">
                    <.icon name="hero-pause-circle" class="size-4" />
                    turn {item.turn} paused after {item.rounds_used} rounds — progress retained
                  </div>
                <% :extended -> %>
                  <div class="divider my-1 text-[11px] uppercase tracking-wide text-accent">
                    operator extended turn {item.turn} by {item.additional_rounds} rounds
                  </div>
                <% :user -> %>
                  <div class="rounded-box border border-base-300 bg-base-200 p-4">
                    <div class="flex items-center gap-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                      <.actor_badge id={"actor-t-#{item.event_id}"} actor={item_actor(item)} />
                      <.work_badge label="gave instruction" />
                    </div>
                    <p class="mt-2 whitespace-pre-wrap">{item.text}</p>
                  </div>
                <% :prompt -> %>
                  <div
                    id="session-prompt"
                    class="rounded-box border border-base-300 bg-base-200 p-4"
                  >
                    <div class="flex items-center gap-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                      <.actor_badge id={"actor-t-#{item.event_id}"} actor={item_actor(item)} />
                      <.work_badge label="started session" />
                      <span
                        :if={item.model}
                        class="ms-auto font-mono normal-case tracking-normal text-base-content/40"
                      >
                        {item.model}
                      </span>
                    </div>
                    <p class="mt-2 whitespace-pre-wrap">{item.text}</p>
                  </div>
                <% :assistant -> %>
                  <div class="rounded-box border border-base-300 bg-base-100 p-4">
                    <div class="flex items-center gap-2 text-xs font-semibold uppercase tracking-wide text-info">
                      <.actor_badge id={"actor-t-#{item.event_id}"} actor={item_actor(item)} />
                      <.work_badge label="reasoned and responded" />
                      <span
                        :if={item.turn}
                        class="ms-auto font-normal normal-case tracking-normal text-base-content/40"
                      >
                        turn {item.turn}
                      </span>
                    </div>
                    <p class="mt-2 whitespace-pre-wrap">{item.text}</p>
                  </div>
                <% :tool -> %>
                  <div class="rounded-box border border-base-300 bg-base-100 px-4 py-3">
                    <div class="flex items-center gap-2">
                      <.actor_badge id={"actor-t-#{item.event_id}"} actor={item_actor(item)} />
                      <.work_badge label="requested tool action" />
                      <span class="badge badge-success badge-outline font-mono">{item.name}</span>
                      <span :if={is_nil(item.result)} class="badge badge-ghost badge-sm gap-1.5">
                        <span class="size-1.5 rounded-full bg-current motion-safe:animate-pulse" />
                        running
                      </span>
                      <span
                        :if={item.result && item.result.is_error}
                        class="badge badge-error badge-sm"
                      >
                        error
                      </span>
                      <span
                        :if={item.result}
                        class="ms-auto text-xs tabular-nums text-base-content/40"
                      >
                        {format_latency(DateTime.diff(item.result.at, item.at, :microsecond) / 1000)}
                      </span>
                      <span class={[!item.result && "ms-auto"]}>
                        <.guide_hint anchor="tools" label="how tools work" />
                      </span>
                    </div>
                    <details class="mt-2">
                      <summary class="cursor-pointer select-none text-xs text-base-content/60 hover:text-base-content">
                        input
                      </summary>
                      <pre class="mt-1 overflow-x-auto rounded bg-base-200 p-3 text-xs">{payload_json(item.input)}</pre>
                    </details>
                    <details :if={item.result}>
                      <summary class="cursor-pointer select-none text-xs text-base-content/60 hover:text-base-content">
                        result
                      </summary>
                      <pre class={[
                        "mt-1 overflow-x-auto whitespace-pre-wrap rounded bg-base-200 p-3 text-xs",
                        item.result.is_error && "text-error"
                      ]}>{result_text(item.result.content)}</pre>
                      <div class="mt-2 flex flex-wrap items-center gap-2 text-xs text-base-content/60">
                        <.actor_badge actor={actor_from(item.result.provenance)} />
                        <span>recorded this result</span>
                      </div>
                    </details>
                  </div>
                <% :permission -> %>
                  <%= if item.status == :pending do %>
                    <div
                      id={"permission-#{item.event_id}"}
                      class="rounded-box border-2 border-warning bg-warning/10 p-4"
                    >
                      <div class="flex flex-wrap items-center gap-2 text-xs font-semibold uppercase tracking-wide text-warning">
                        <.icon name="hero-shield-exclamation" class="size-4" /> Approval required
                        <span class="badge badge-warning badge-outline font-mono normal-case tracking-normal">
                          {item.name}
                        </span>
                        <span class="ms-auto normal-case tracking-normal">
                          <.guide_hint anchor="permission-gate" label="why the gate?" />
                        </span>
                      </div>
                      <ol class="mt-3 space-y-2 text-xs text-base-content/70">
                        <li
                          id={"approval-requester-#{item.event_id}"}
                          class="flex flex-wrap items-center gap-2"
                        >
                          <.actor_badge actor={initiator_from(item.provenance)} />
                          <span>requested <span class="font-mono">{item.name}</span>.</span>
                        </li>
                        <li
                          id={"approval-harness-#{item.event_id}"}
                          class="flex flex-wrap items-center gap-2"
                        >
                          <.actor_badge actor={actor_from(item.provenance)} />
                          <span>evaluated the request and paused execution.</span>
                        </li>
                        <li
                          id={"approval-authorizer-#{item.event_id}"}
                          class="flex flex-wrap items-center gap-2"
                        >
                          <.actor_badge actor={%{"type" => "operator", "id" => "operator"}} />
                          <span>can authorize or deny it.</span>
                        </li>
                        <li
                          id={"approval-executor-#{item.event_id}"}
                          class="flex flex-wrap items-center gap-2"
                        >
                          <.actor_badge actor={executor_from(item.provenance)} />
                          <span>will execute only after approval.</span>
                        </li>
                      </ol>
                      <pre class="mt-2 overflow-x-auto rounded bg-base-200 p-3 text-xs">{payload_json(item.input)}</pre>
                      <div :if={@alive?} class="mt-3 flex gap-2">
                        <button
                          id={"allow-#{item.event_id}"}
                          phx-click="decide"
                          phx-value-id={item.event_id}
                          phx-value-decision="allow"
                          class="btn btn-success btn-sm"
                        >
                          Allow
                        </button>
                        <button
                          id={"deny-#{item.event_id}"}
                          phx-click="decide"
                          phx-value-id={item.event_id}
                          phx-value-decision="deny"
                          class="btn btn-outline btn-error btn-sm"
                        >
                          Deny
                        </button>
                      </div>
                      <p :if={!@alive?} class="mt-3 text-xs text-warning">
                        awaiting a decision, but the session process is no longer alive
                      </p>
                    </div>
                  <% else %>
                    <div
                      id={"permission-#{item.event_id}"}
                      class="flex items-center gap-2 px-4 text-xs text-base-content/60"
                    >
                      <.icon name="hero-shield-check" class="size-3.5" />
                      <span id={"approval-status-#{item.event_id}"}>{permission_decider(item)}</span>
                      <span class={[
                        "font-semibold",
                        if(item.status == :allowed, do: "text-success", else: "text-error")
                      ]}>
                        {item.status}
                      </span>
                      · <span class="font-mono">{item.name}</span>
                    </div>
                    <ol class="mt-2 space-y-1 px-4 text-xs text-base-content/60">
                      <li id={"approval-requester-#{item.event_id}"}>
                        {actor_label(initiator_from(item.provenance))} requested the action.
                      </li>
                      <li id={"approval-harness-#{item.event_id}"}>
                        State Agent Harness evaluated and paused it.
                      </li>
                      <li id={"approval-authorizer-#{item.event_id}"}>
                        {permission_decision(item)}
                      </li>
                      <li :if={item.execution_provenance} id={"approval-executor-#{item.event_id}"}>
                        {actor_label(actor_from(item.execution_provenance))} executed it; the result returned.
                      </li>
                      <li :if={item.resumed_provenance} id={"approval-resumed-#{item.event_id}"}>
                        {actor_label(actor_from(item.resumed_provenance))} resumed reasoning.
                      </li>
                    </ol>
                  <% end %>
                <% :error -> %>
                  <div class="rounded-box border border-error/40 bg-error/10 p-4 text-error">
                    <div class="flex items-center gap-2 text-xs font-semibold uppercase tracking-wide">
                      <.icon name="hero-exclamation-triangle" class="size-4" /> Error
                      <.actor_badge id={"actor-t-#{item.event_id}"} actor={item_actor(item)} />
                    </div>
                    <pre class="mt-2 overflow-x-auto whitespace-pre-wrap text-xs">{payload_json(item.payload)}</pre>
                  </div>
                <% :ended -> %>
                  <div class="divider my-2 text-xs text-base-content/50">
                    session ended · stop_reason: {item.stop_reason}
                  </div>
              <% end %>
            </div>
            <div
              data-live-edge-sentinel
              id="transcript-sentinel"
              aria-hidden="true"
              class="h-px w-full"
            >
            </div>
            <button
              type="button"
              id="transcript-jump"
              data-live-edge-jump
              hidden
              class="btn btn-primary btn-sm sticky bottom-3 ms-auto shadow-lg"
            >
              <.icon name="hero-arrow-down" class="size-4" /> Jump to latest
            </button>
          </div>
        <% :raw -> %>
          <div id="raw-presentation" class="space-y-3">
            <div class="flex flex-wrap items-center gap-2 rounded-box border border-base-300 bg-base-100 px-3 py-2 text-xs">
              <span id="raw-filter-state" class="font-medium">
                {if(@raw_include_tokens?, do: "Token events visible", else: "Token events hidden")}
              </span>
              <span id="raw-hidden-token-count" class="text-base-content/55">
                <%= if @raw_include_tokens? do %>
                  0 hidden of {@hidden_token_count} token events
                <% else %>
                  {@hidden_token_count} hidden token events
                <% end %>
              </span>
              <button
                id="raw-toggle-tokens"
                type="button"
                phx-click="set_raw_filter"
                phx-value-tokens={if(@raw_include_tokens?, do: "hide", else: "show")}
                class="btn btn-ghost btn-xs ms-auto"
              >
                {if(@raw_include_tokens?, do: "Hide tokens", else: "Show tokens")}
              </button>
            </div>
            <button
              :if={@raw_has_more?}
              id="raw-load-earlier"
              type="button"
              phx-click="load_earlier_raw"
              disabled={@raw_pending != nil}
              class="btn btn-outline btn-sm w-full"
            >
              {if(@raw_pending, do: "Loading earlier events…", else: "Load earlier events")}
            </button>
            <div
              id="raw-feed"
              phx-update="stream"
              phx-hook=".LiveEdge"
              data-live-edge-id={@max_id}
              data-live-edge-generation={@raw_generation}
              data-preserve-prepends="true"
              class="max-h-[70vh] divide-y divide-base-300 overflow-y-auto overscroll-contain scroll-smooth rounded-box border border-base-300 bg-base-100"
            >
              <details
                :for={{dom_id, event} <- @streams.raw_events}
                id={dom_id}
                class="px-3 py-2"
              >
                <summary
                  class="flex cursor-pointer select-none items-center gap-3 overflow-hidden"
                  phx-click="expand_raw"
                  phx-value-event_id={event.event_id}
                >
                  <span class="w-8 shrink-0 text-right font-mono text-xs text-base-content/40">#{event.id}</span>
                  <span class="shrink-0 font-mono text-xs text-base-content/70">{format_time(event.at)}</span>
                  <.type_badge type={event.type} />
                  <.actor_badge
                    id={"actor-raw-#{event.event_id}"}
                    actor={actor_from(Event.normalized_provenance(event))}
                  />
                  <span class="min-w-0 truncate font-mono text-xs text-base-content/50">
                    {payload_summary(event.payload)}
                  </span>
                </summary>
                <div id={"raw-provenance-#{event.event_id}"} class="mt-2 flex flex-wrap gap-2 text-xs">
                  <.work_badge label={event_work(event.type)} />
                  <span
                    :if={event.provenance == nil}
                    id={"raw-legacy-#{event.event_id}"}
                    class="text-base-content/50"
                  >
                    Legacy event · provenance unavailable
                  </span>
                  <span :if={event.causation_id} class="font-mono text-base-content/50">caused by {event.causation_id}</span>
                  <span :if={event.correlation_id} class="font-mono text-base-content/50">correlation {event.correlation_id}</span>
                </div>
                <p :if={event.type == "llm.request"} class="mt-2 text-xs text-base-content/50">
                  the exact wire request — the system prompt travels in
                  <code class="font-mono" phx-no-curly-interpolation>raw.messages[0]</code>
                  · <.guide_hint anchor="system-prompt" label="how it is assembled" />
                </p>
                <p
                  :if={event.type == "llm.request" && event.payload["history_truncated"]}
                  id={"raw-truncated-#{event.event_id}"}
                  class="mt-1 text-xs text-base-content/50"
                >
                  follow-up round — stores only the messages added since the previous request
                  ({event.payload["history_truncated"]["omitted_messages"]} earlier messages ride in prior
                  <code class="font-mono">llm.request</code>
                  events); the resume fold stitches them back
                </p>
                <p :if={event.type == "llm.token"} class="mt-2 text-xs text-base-content/50">
                  one verbatim SSE delta chunk — the answer arrives piece by piece and is
                  re-assembled into the <code class="font-mono">llm.response</code> that follows
                  · <.guide_hint anchor="streaming" label="how streaming works" />
                </p>
                <%= if payload = raw_payload(@raw_payloads, event.event_id) do %>
                  <pre class="mt-2 overflow-x-auto rounded bg-base-200 p-3 text-xs">{payload}</pre>
                <% else %>
                  <pre
                    id={"raw-payload-pending-#{event.event_id}"}
                    class="mt-2 overflow-x-auto rounded bg-base-200 p-3 text-xs text-base-content/40"
                  >payload renders on expand — reopen this row to load it</pre>
                <% end %>
              </details>
              <div data-live-edge-sentinel id="raw-sentinel" aria-hidden="true" class="h-px w-full">
              </div>
              <button
                type="button"
                id="raw-jump"
                data-live-edge-jump
                hidden
                class="btn btn-primary btn-sm sticky bottom-3 float-end me-3 mb-3 shadow-lg"
              >
                <.icon name="hero-arrow-down" class="size-4" /> Jump to latest
              </button>
            </div>
          </div>
        <% :stats -> %>
          <div id="stats" class="space-y-6">
            <div class="grid grid-cols-2 gap-4 sm:grid-cols-4">
              <div class="rounded-box border border-base-300 bg-base-100 p-4">
                <div class="text-xs uppercase tracking-wide text-base-content/60">Input tokens</div>
                <div id="stat-input-tokens" class="mt-1 text-2xl font-semibold tabular-nums">
                  {@stats.input_tokens}
                </div>
              </div>
              <div class="rounded-box border border-base-300 bg-base-100 p-4">
                <div class="text-xs uppercase tracking-wide text-base-content/60">Output tokens</div>
                <div id="stat-output-tokens" class="mt-1 text-2xl font-semibold tabular-nums">
                  {@stats.output_tokens}
                </div>
              </div>
              <div class="rounded-box border border-base-300 bg-base-100 p-4">
                <div class="text-xs uppercase tracking-wide text-base-content/60">Turns</div>
                <div id="stat-turns" class="mt-1 text-2xl font-semibold tabular-nums">
                  {@stats.turns}
                </div>
              </div>
              <div class="rounded-box border border-base-300 bg-base-100 p-4">
                <div class="text-xs uppercase tracking-wide text-base-content/60">Duration</div>
                <div id="stat-duration" class="mt-1 text-2xl font-semibold tabular-nums">
                  {format_duration(@stats.duration_ms)}
                </div>
              </div>
            </div>

            <div class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
              <table class="table table-sm" id="tool-latency">
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-base-content/60">
                    <th>Tool call</th>
                    <th>Status</th>
                    <th class="text-right">Latency</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={{call, i} <- Enum.with_index(@stats.tool_calls)} id={"tool-lat-#{i}"}>
                    <td class="font-mono">{call.name}</td>
                    <td>
                      <span class={["badge badge-sm", call_status_class(call)]}>
                        {call_status_label(call)}
                      </span>
                    </td>
                    <td class="text-right tabular-nums">{format_latency(call.latency_ms)}</td>
                  </tr>
                </tbody>
              </table>
              <p :if={@stats.tool_calls == []} class="p-6 text-center text-sm text-base-content/50">
                No tool calls in this session.
              </p>
            </div>

            <div class="overflow-x-auto rounded-box border border-base-300 bg-base-100">
              <table class="table table-sm" id="per-turn-stats">
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-base-content/60">
                    <th>Turn</th>
                    <th class="text-right">Rounds</th>
                    <th class="text-right">Input tokens</th>
                    <th class="text-right">Output tokens</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={turn <- @stats.per_turn} id={"turn-stat-#{turn.turn}"}>
                    <td class="tabular-nums">{turn.turn}</td>
                    <td class="text-right tabular-nums">{turn.rounds}</td>
                    <td class="text-right tabular-nums">{turn.input_tokens}</td>
                    <td class="text-right tabular-nums">{turn.output_tokens}</td>
                  </tr>
                </tbody>
              </table>
              <p :if={@stats.per_turn == []} class="p-6 text-center text-sm text-base-content/50">
                No LLM activity in this session yet.
              </p>
            </div>
          </div>
      <% end %>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".LiveEdge">
        export default {
          mounted() {
            this.following = true
            this.lastLiveEdgeId = this.el.dataset.liveEdgeId
            this.onScroll = () => this.syncFollowState()
            this.onJump = () => {
              this.following = true
              this.syncJumpControl()
              this.scrollToLatest("smooth")
            }

            this.el.addEventListener("scroll", this.onScroll, {passive: true})
            this.jumpControl()?.addEventListener("click", this.onJump)
            this.observeSentinel()
            requestAnimationFrame(() => this.scrollToLatest("auto"))
          },

          beforeUpdate() {
            this.rawAnchors = []

            if (this.el.dataset.preservePrepends === "true") {
              const viewportTop = this.el.getBoundingClientRect().top
              const rows = Array.from(this.el.querySelectorAll(":scope > details[id^='raw-']"))
              const visibleIndex = rows.findIndex(row => row.getBoundingClientRect().bottom >= viewportTop)
              const anchorIndex = Math.max(visibleIndex, 0)

              this.rawAnchors = rows.slice(anchorIndex, anchorIndex + 2).map(row => ({
                id: row.id,
                top: row.getBoundingClientRect().top,
                generation: this.el.dataset.liveEdgeGeneration
              }))
            }
          },

          updated() {
            const liveEdgeAdvanced = this.el.dataset.liveEdgeId !== this.lastLiveEdgeId
            const anchor = this.rawAnchors?.find(candidate => document.getElementById(candidate.id))

            if (anchor &&
                anchor.generation === this.el.dataset.liveEdgeGeneration &&
                (!liveEdgeAdvanced || !this.following)) {
              const retained = document.getElementById(anchor.id)
              if (retained) this.el.scrollTop += retained.getBoundingClientRect().top - anchor.top
            }

            this.lastLiveEdgeId = this.el.dataset.liveEdgeId
            this.observeSentinel()
            const jumpControl = this.jumpControl()
            jumpControl?.removeEventListener("click", this.onJump)
            jumpControl?.addEventListener("click", this.onJump)

            if (liveEdgeAdvanced && this.following) this.scrollToLatest("auto")
            this.syncFollowState()
          },

          reconnected() {
            if (this.following) requestAnimationFrame(() => this.scrollToLatest("auto"))
            else this.syncJumpControl()
          },

          destroyed() {
            this.el.removeEventListener("scroll", this.onScroll)
            this.jumpControl()?.removeEventListener("click", this.onJump)
            this.observer?.disconnect()
          },

          observeSentinel() {
            this.observer?.disconnect()
            const sentinel = this.sentinel()
            if (!sentinel) return

            this.observer = new IntersectionObserver(
              entries => {
                if (entries.some(entry => entry.isIntersecting)) {
                  this.following = true
                  this.syncJumpControl()
                }
              },
              {root: this.el, threshold: 0}
            )
            this.observer.observe(sentinel)
          },

          syncFollowState() {
            this.following = this.nearBottom()
            this.syncJumpControl()
          },

          nearBottom() {
            return this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight <= 48
          },

          syncJumpControl() {
            const control = this.jumpControl()
            if (control) control.hidden = this.following
          },

          scrollToLatest(behavior) {
            if (!this.sentinel()) return
            this.el.scrollTo({top: this.el.scrollHeight, behavior})
          },

          sentinel() {
            return this.el.querySelector(":scope > [data-live-edge-sentinel]")
          },

          jumpControl() {
            return this.el.querySelector(":scope > [data-live-edge-jump]")
          }
        }
      </script>

      <section
        :if={@alive? and @state == :paused and @active_runner["id"] == "native"}
        id="round-extension"
        class="rounded-2xl border border-warning/40 bg-warning/10 p-5 shadow-sm"
      >
        <div class="flex gap-3">
          <div class="flex size-10 shrink-0 items-center justify-center rounded-xl bg-warning/15 text-warning">
            <.icon name="hero-clock" class="size-5" />
          </div>
          <div class="min-w-0 flex-1">
            <h2 class="font-semibold">This turn reached its round budget</h2>
            <p class="mt-1 text-sm text-base-content/70">
              The agent's progress is retained after {@round_pause["rounds_used"]} rounds.
              Extend this same turn so it can finish—no new prompt or restart required.
            </p>
            <div class="mt-4 flex flex-wrap gap-2">
              <button
                id="extend-turn-10"
                type="button"
                phx-click="extend_turn"
                phx-value-rounds="10"
                class="btn btn-warning btn-sm"
              >
                Extend by 10 rounds
              </button>
              <button
                id="extend-turn-25"
                type="button"
                phx-click="extend_turn"
                phx-value-rounds="25"
                class="btn btn-outline btn-warning btn-sm"
              >
                Extend by 25 rounds
              </button>
            </div>
          </div>
        </div>
      </section>

      <.form
        :if={@alive? and @state == :idle}
        for={@message_form}
        id="send-message-form"
        phx-submit="send_message"
        class="space-y-2 rounded-box border border-base-300 bg-base-100 p-4"
      >
        <div class="flex items-center gap-2 text-xs font-semibold uppercase tracking-wide text-base-content/60">
          <.icon name="hero-chat-bubble-left-right" class="size-3.5" /> Continue the conversation
          <span class="ms-auto normal-case tracking-normal font-normal">
            <.guide_hint anchor="session" label="how turns work" />
          </span>
        </div>
        <.file_mention_composer
          id="message-file-composer"
          composer="message"
          authority={file_mention_authority_from_assigns(assigns)}
          mention={@file_mention}
          mentions_id="message-file-mentions"
          results_id="message-file-results"
          chooser_id="message-file-chooser"
        >
          <.input
            id="message-text"
            type="textarea"
            field={@message_form[:text]}
            placeholder="Next message — use @ to mention a project file…"
          />
        </.file_mention_composer>
        <div class="flex justify-end">
          <.button variant="primary">Send</.button>
        </div>
      </.form>

      <p
        :if={@alive? and @state == :running}
        id="turn-running-note"
        class="rounded-box border border-base-300 bg-base-100 p-4 text-xs text-base-content/50"
      >
        A turn is running — the session takes one message per turn. Wait for
        <code class="font-mono">turn.completed</code> (or Cancel) before sending the next one.
      </p>

      <div
        :if={!@alive? and display_state(@state, @alive?) == :stale}
        id="stale-session-note"
        class="rounded-box border border-base-300 bg-base-200 p-4 text-xs text-base-content/60"
      >
        The log says this session is idle, but no process is registered for its id
        (it likely crashed or the node restarted) — it cannot accept messages.
        <%= if @state == :paused do %>
          The in-memory continuation is no longer available, so this interrupted turn cannot be extended.
        <% else %>
          Resume rebuilds the history from the event log and restarts it under the same id.
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp result_text(content) when is_binary(content), do: content
  defp result_text(content), do: payload_json(content)

  defp raw_payload(payloads, event_id), do: Map.get(payloads, event_id)

  defp call_status_class(%{latency_ms: nil}), do: "badge-ghost"
  defp call_status_class(%{is_error: true}), do: "badge-error"
  defp call_status_class(_call), do: "badge-success badge-outline"

  defp call_status_label(%{latency_ms: nil}), do: "running"
  defp call_status_label(%{is_error: true}), do: "error"
  defp call_status_label(_call), do: "ok"

  defp actor_from(provenance), do: provenance_actor(provenance)
  defp initiator_from(provenance), do: provenance["initiated_by"]

  defp executor_from(provenance),
    do: provenance["executor"] || %{"type" => "tool", "id" => "pending"}

  defp item_actor(item), do: actor_from(item.provenance)

  defp selection_source_label(:session_override), do: "Session override"
  defp selection_source_label(:runner_default), do: "Runner default"
  defp selection_source_label(:harness_default), do: "Harness default"
  defp selection_source_label(:provider_default), do: "Provider default"

  defp orchestration_pattern_label("autonomous_delegator"), do: "Autonomous delegator"
  defp orchestration_pattern_label("prompt_feeder"), do: "Prompt feeder"
  defp orchestration_pattern_label("serial_pipeline"), do: "Serial pipeline"

  # Legacy logs predate the knob; the resolved default is what the loop runs.
  defp orchestration_pattern_label(nil), do: "Autonomous delegator (default)"

  defp orchestration_pattern_label(pattern) when is_atom(pattern),
    do: pattern |> Atom.to_string() |> orchestration_pattern_label()

  defp orchestration_pattern_label(other), do: to_string(other)

  defp delegation_rationale(%{"code" => code}), do: "Routing rationale: #{code}."
  defp delegation_rationale(_rationale), do: "Routing rationale recorded in the event log."

  defp candidate_dom_id(candidate) do
    public_id =
      [candidate["harness_id"], candidate["model_id"] || ""]
      |> then(fn parts ->
        if candidate["permission_mode_id"],
          do: parts ++ [candidate["permission_mode_id"]],
          else: parts
      end)
      |> Enum.join(<<0>>)

    readable =
      [candidate["harness_id"], candidate["model_id"], candidate["permission_mode_id"]]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("-")
      |> String.replace(~r/[^a-zA-Z0-9_-]/, "-")
      |> String.slice(0, 40)

    digest = public_id |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
    readable <> "-" <> String.slice(digest, 0, 16)
  end

  defp empty_to_nil(nil), do: nil
  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value

  defp delegation_decision(%{"decision" => "reject"}), do: {:ok, :reject, nil}

  defp delegation_decision(%{"decision" => "approve", "harness_id" => harness_id} = params)
       when is_binary(harness_id) and harness_id != "" do
    selection =
      %{
        harness_id: harness_id,
        model_id: empty_to_nil(params["model_id"]),
        permission_mode_id: empty_to_nil(params["permission_mode_id"])
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    {:ok, :approve, selection}
  end

  defp delegation_decision(_params), do: {:error, :invalid_decision}

  defp delegation_decision_error(:already_decided),
    do: "This delegation already has an operator decision."

  defp delegation_decision_error(:stale_acknowledgement),
    do: "That request was replaced by a newer one. Review the current card."

  defp delegation_decision_error(:operator_identity_required),
    do: "Approving access needs a verified operator login."

  defp delegation_decision_error(:ineligible_selection),
    do: "That harness and model were not eligible in the recorded routing decision."

  defp delegation_decision_error(reason),
    do: Diagnostics.format_error(reason, "Could not record delegation decision")

  defp acknowledgement_rows(%{acknowledgement: request, requested: requested}) do
    context = request.context
    workspace = context["workspace"]
    mode = request.permission_mode

    [
      {"Objective", requested["objective"]},
      {"Harness", request.selection.harness_id},
      {"Model", request.selection.model_id || "harness default"},
      {"Permission mode",
       [mode && mode["label"], context["permission_mode_id"]]
       |> Enum.reject(&is_nil/1)
       |> Enum.join(" · ")},
      {"Access", permission_access(mode)},
      {"Workspace", workspace["path"]},
      {"Workspace kind",
       if(workspace["project_id"],
         do: "project #{workspace["project_id"]}",
         else: workspace["kind"]
       )}
    ]
  end

  defp permission_access(nil), do: "Details unavailable. Judge by the permission mode ID."

  defp permission_access(mode) do
    "files: #{mode["filesystem"]}, commands: #{mode["commands"]}, network: #{mode["network"]}" <>
      if(mode["description"], do: "\n#{mode["description"]}", else: "")
  end

  defp delegation_result(lifecycle) do
    details = lifecycle["details"] || %{}
    result = lifecycle["result"] || %{}

    cond do
      details["final_text"] ->
        String.slice(to_string(details["final_text"]), 0, 300)

      result["final_text"] ->
        String.slice(to_string(result["final_text"]), 0, 300)

      lifecycle["reason"] ->
        "#{lifecycle["reason"]}"

      lifecycle["partial_result"] ->
        inspect(lifecycle["partial_result"])

      true ->
        "Latest lifecycle event: #{(lifecycle["schema_version"] && "recorded") || "unknown"}."
    end
  end

  defp delegation_workspace_lineage(lifecycle) do
    lifecycle
    |> Enum.find_value(& &1["workspace_lineage"])
    |> case do
      %{"relationship" => "same_project", "child" => child} ->
        "workspace: same project · #{child["path"]}"

      %{"relationship" => "isolated_child", "child" => child} ->
        "workspace: isolated child · #{child["path"]}"

      _ ->
        nil
    end
  end

  # A check nobody answered was denied by the harness, not by the operator.
  defp permission_timed_out?(item),
    do: match?(%{"actor" => %{"id" => "permission_timeout"}}, item.decision_provenance)

  defp permission_decider(item),
    do: if(permission_timed_out?(item), do: "Timed out", else: "Operator")

  defp permission_decision(item) do
    if permission_timed_out?(item),
      do: "Nobody decided in time, so the harness denied the request.",
      else: "Operator #{item.status} the request."
  end

  defp event_work("session.started"), do: "session lifecycle"
  defp event_work("session.ended"), do: "session lifecycle"
  defp event_work("turn.paused"), do: "round-budget pause"
  defp event_work("turn.extended"), do: "operator extension"
  defp event_work("permission.check"), do: "approval decision"
  defp event_work("tool.call"), do: "requested tool action"
  defp event_work("tool.result"), do: "executed tool action"
  defp event_work("message.user"), do: "user instruction"
  defp event_work("llm.request"), do: "reasoning request"
  defp event_work("llm.response"), do: "reasoning response"
  defp event_work("llm.token"), do: "streaming response"
  defp event_work("error"), do: "reported error"
  defp event_work("browser.host.connected"), do: "browser host connected"
  defp event_work("browser.host.disconnected"), do: "browser host disconnected"
  defp event_work("browser.host.rejected"), do: "browser host rejected"
  defp event_work("browser.attachment.changed"), do: "browser attachment changed"
  defp event_work("browser.request.started"), do: "browser request started"
  defp event_work("browser.request.completed"), do: "browser request completed"
  defp event_work("browser.request.failed"), do: "browser request failed"
  defp event_work("browser.artifact.stored"), do: "browser artifact stored"
  defp event_work("browser.wire"), do: "browser wire evidence"
  defp event_work(_type), do: "runner work"
end
