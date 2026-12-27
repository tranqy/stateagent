defmodule Stateagent.Events.ConsoleLogger do
  @moduledoc """
  Dev-time firehose viewer: subscribes to `"events:firehose"` and prints one
  concise colored line per event (type, session, payload summary).

  `llm.token` events are skipped: a streaming turn emits one per SSE delta
  chunk (thousands on a reasoning model), and printing at token rate would
  bury every other event. Same volume guard as the Observatory firehose's
  default; the raw event log still has every token.

  Started in the supervision tree only when `:stateagent, :start_console_logger`
  is set (see `config/dev.exs`). This is the "watch everything" view until the
  LiveView observatory exists (Phase 2). It is a pure subscriber — losing it
  loses nothing but the pretty printing.
  """

  use GenServer

  alias Stateagent.Diagnostics
  alias Stateagent.Events
  alias Stateagent.Events.Event

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ok = Events.subscribe_firehose()
    {:ok, %{}}
  end

  @impl true
  def handle_info({:stateagent_event, %Event{type: "llm.token"}}, state) do
    {:noreply, state}
  end

  def handle_info({:stateagent_event, %Event{} = event}, state) do
    IO.puts(format(event))
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @doc false
  def format(%Event{} = event) do
    IO.ANSI.format([
      :faint,
      timestamp(event.at),
      :reset,
      " ",
      type_color(event.type),
      :bright,
      String.pad_trailing(event.type, 16),
      :reset,
      " ",
      :cyan,
      identity(event.session_id, :correlation_id),
      :reset,
      " event_id=",
      identity(event.event_id, :correlation_id),
      " correlation_id=",
      identity(event.correlation_id, :correlation_id),
      " provenance=",
      provenance_identity(event),
      "  ",
      :faint,
      Diagnostics.format_error(event.payload, "event recorded"),
      :reset
    ])
    |> IO.iodata_to_binary()
  end

  defp timestamp(%DateTime{microsecond: {us, _precision}} = at) do
    millis = us |> div(1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    Calendar.strftime(at, "%H:%M:%S.") <> millis
  end

  defp type_color("session." <> _), do: :magenta
  defp type_color("turn." <> _), do: :magenta
  defp type_color("message." <> _), do: :cyan
  defp type_color("llm." <> _), do: :blue
  defp type_color("tool." <> _), do: :green
  defp type_color("permission." <> _), do: :yellow
  defp type_color("error"), do: :red
  defp type_color(_), do: :white

  defp provenance_identity(event) do
    provenance = Event.normalized_provenance(event)
    actor = Map.get(provenance, "actor", %{})
    initiator = Map.get(provenance, "initiated_by", %{})

    "actor:" <> actor_identity(actor) <> ",initiated_by:" <> actor_identity(initiator)
  end

  defp actor_identity(actor) do
    identity(Map.get(actor, "type"), :type) <>
      ":" <>
      identity(Map.get(actor, "id"), :correlation_id)
  end

  defp identity(value, key),
    do: Map.get(Diagnostics.safe_error(%{key => value}), key, "unknown")
end
