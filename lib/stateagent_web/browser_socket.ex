defmodule StateagentWeb.BrowserSocket do
  @moduledoc """
  Socket for the browser-host extension.

  Connecting proves nothing: request URLs end up in proxy and access logs, so
  credentials are not accepted here. `StateagentWeb.BrowserChannel` authenticates
  the join payload instead. Extensions before 0.3.0 still send credentials in
  the URL, so connections are not logged.
  """

  use Phoenix.Socket, log: false

  channel "browser:host", StateagentWeb.BrowserChannel

  @impl true
  def connect(_params, socket, _connect_info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil

  @doc """
  Whether a WebSocket origin is a Firefox extension. Its host is a random ID that
  differs per installation, so only the scheme can be checked. This keeps web
  pages out; the credential is what identifies a host.
  """
  def extension_origin?(%URI{scheme: scheme}), do: scheme == "moz-extension"
end
