defmodule StateagentWeb.BrowserChannel do
  @moduledoc """
  WebSocket channel bridging the browser-host extension to the broker.

  The join payload is `%{"auth" => auth, "hello" => envelope}`. `auth` holds a
  pairing code, or a host ID and credential. It stays outside the protocol
  envelope, and joins are not logged, so it reaches neither events nor logs.
  """

  # Not `use StateagentWeb, :channel`: that would log join parameters.
  use Phoenix.Channel, log_join: false

  alias Stateagent.Browser.Broker

  @impl true
  def join("browser:host", %{"auth" => auth, "hello" => %{"kind" => "hello"} = hello}, socket)
      when is_map(auth) do
    auth = Map.take(auth, ["pairing_code", "host_id", "credential"])

    case connect_host(auth, hello) do
      {:ok, connection} ->
        welcome = %{
          "protocol_version" => 1,
          "kind" => "welcome",
          "message_id" => Ecto.UUID.generate(),
          "connection_generation" => connection.generation,
          "sequence" => 1,
          "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "body" => %{
            "accepted_protocol_version" => 1,
            "capability_hash" => connection.capabilities["capability_hash"]
          }
        }

        reply = %{
          "host_id" => connection.host_id,
          "welcome" => welcome
        }

        # A newly issued installation credential is transport-only. It is not
        # included in protocol envelopes or event evidence.
        reply =
          if Map.has_key?(auth, "pairing_code"),
            do: Map.put(reply, "credential", connection.credential),
            else: reply

        {:ok, reply,
         socket
         |> assign(:browser_host_id, connection.host_id)
         |> assign(:browser_generation, connection.generation)}

      # Retryable, unlike a refused credential: the extension keeps reconnecting.
      {:error, :unavailable} ->
        {:error, %{"reason" => "unavailable"}}

      {:error, _reason} ->
        {:error, %{"reason" => "unauthorized"}}
    end
  end

  # Nobody has authenticated yet, so anything else stops here, before the broker
  # that every connected host shares.
  def join("browser:host", _payload, _socket),
    do: {:error, %{"reason" => "malformed_message"}}

  @impl true
  def handle_in("envelope", envelope, socket) do
    case Broker.receive_envelope(socket.assigns.browser_host_id, envelope) do
      :ok -> {:reply, :ok, socket}
      {:error, error} -> {:reply, {:error, error}, socket}
    end
  end

  @impl true
  def handle_info({:browser_request, envelope}, socket) do
    push(socket, "envelope", envelope)
    {:noreply, socket}
  end

  def handle_info({:browser_cancel, request_id}, socket) do
    push(socket, "cancel", %{"request_id" => request_id})
    {:noreply, socket}
  end

  def handle_info({:browser_fenced, generation}, socket) do
    push(socket, "fenced", %{"connection_generation" => generation})
    {:stop, :normal, socket}
  end

  @impl true
  def terminate(_reason, socket) do
    if host_id = socket.assigns[:browser_host_id] do
      Broker.disconnect(host_id, socket.assigns.browser_generation)
    end

    :ok
  end

  # A busy or restarting broker is a transient failure, not a refusal.
  defp connect_host(auth, hello) do
    Broker.connect(auth, self(), hello)
  catch
    :exit, _reason -> {:error, :unavailable}
  end
end
