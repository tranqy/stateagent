defmodule StateagentWeb.Observatory.FirehoseLive do
  @moduledoc """
  Observatory firehose: a live tail of every event from every session —
  the browser version of `Stateagent.Events.ConsoleLogger`. Keeps a
  bounded buffer (last 200) newest-first; each row links to its
  session. Subscribes before loading and dedupes the overlap by persisted
  database `id`.

  `llm.token` events — one per streamed SSE delta chunk, thousands per
  turn on a reasoning model — are excluded by default: they would push
  every interesting event out of the 200-row window and re-render the
  page at token rate. The "show llm.token" toggle opts back in (buffer
  reload + live tail).
  """

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components

  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Events.Sessions

  @buffer_size 200

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Events.subscribe_firehose()

    {:ok,
     socket
     |> assign(page_title: "Firehose", buffer_size: @buffer_size, show_tokens?: false)
     |> stream_configure(:events, dom_id: &dom_id/1)
     |> load_buffer()}
  end

  @impl true
  def handle_event("toggle_tokens", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_tokens?, not socket.assigns.show_tokens?)
     |> load_buffer()}
  end

  @impl true
  def handle_info({:stateagent_event, %Event{} = event}, socket) do
    cond do
      event.type == "llm.token" and not socket.assigns.show_tokens? ->
        {:noreply, socket}

      socket.assigns.max_id && (is_nil(event.id) || event.id <= socket.assigns.max_id) ->
        {:noreply, socket}

      true ->
        {:noreply,
         socket
         |> assign(:max_id, event.id)
         |> stream_insert(:events, event, at: 0, limit: @buffer_size)}
    end
  end

  # Reloads the bounded buffer honoring the current token toggle, keyed
  # the same way the live tail is (persisted database id).
  defp load_buffer(socket) do
    events = Sessions.recent_events(@buffer_size, exclude_types: excluded_types(socket))

    max_id =
      case events do
        [newest | _rest] -> newest.id
        [] -> nil
      end

    socket
    |> assign(:max_id, max_id)
    |> stream(:events, events, reset: true)
  end

  defp excluded_types(%{assigns: %{show_tokens?: true}}), do: []
  defp excluded_types(_socket), do: ["llm.token"]

  defp dom_id(%Event{id: id}), do: "fh-#{id}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:firehose} />

      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h1 class="text-sm font-semibold uppercase tracking-wide text-base-content/70">
          Firehose
        </h1>
        <div class="flex items-center gap-4">
          <label class="flex cursor-pointer items-center gap-2 text-xs text-base-content/60">
            <input
              type="checkbox"
              id="toggle-tokens"
              phx-click="toggle_tokens"
              checked={@show_tokens?}
              class="checkbox checkbox-xs checkbox-info"
            /> show <span class="font-mono">llm.token</span> (one per streamed delta)
          </label>
          <p class="text-xs text-base-content/50">
            every event, every session, newest first (last {@buffer_size})
          </p>
        </div>
      </div>

      <div
        id="firehose"
        phx-update="stream"
        class="divide-y divide-base-300 rounded-box border border-base-300 bg-base-100 font-mono text-xs"
      >
        <p id="firehose-empty" class="hidden p-8 text-center text-sm text-base-content/50 only:block">
          Waiting for events…
        </p>
        <div
          :for={{dom_id, event} <- @streams.events}
          id={dom_id}
          class="flex items-center gap-3 px-3 py-1.5"
        >
          <span class="shrink-0 text-base-content/50">{format_time(event.at)}</span>
          <.type_badge type={event.type} />
          <.actor_badge
            id={"#{dom_id}-actor"}
            actor={provenance_actor(Event.normalized_provenance(event))}
          />
          <.work_badge id={"#{dom_id}-work"} label={event_work(event.type)} />
          <span
            :if={event.provenance == nil}
            id={"#{dom_id}-legacy"}
            class="shrink-0 text-base-content/40"
          >
            Legacy event · provenance unavailable
          </span>
          <.link
            navigate={~p"/observatory/session/#{event.session_id}"}
            class="link link-hover shrink-0 text-primary"
          >
            {event.session_id}
          </.link>
          <span class="min-w-0 truncate text-base-content/50">
            {payload_summary(event.payload)}
          </span>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp event_work("permission.check"), do: "approval"
  defp event_work("tool.call"), do: "tool request"
  defp event_work("tool.result"), do: "tool result"
  defp event_work("message.user"), do: "instruction"
  defp event_work("llm.request"), do: "reasoning"
  defp event_work("llm.response"), do: "response"
  defp event_work("llm.token"), do: "streaming"
  defp event_work("browser.host.connected"), do: "host connected"
  defp event_work("browser.host.disconnected"), do: "host disconnected"
  defp event_work("browser.host.rejected"), do: "host rejected"
  defp event_work("browser.attachment.changed"), do: "attachment changed"
  defp event_work("browser.request.started"), do: "request started"
  defp event_work("browser.request.completed"), do: "request completed"
  defp event_work("browser.request.failed"), do: "request failed"
  defp event_work("browser.artifact.stored"), do: "artifact stored"
  defp event_work("browser.wire"), do: "wire evidence"
  defp event_work(type), do: type |> String.split(".") |> List.first()
end
