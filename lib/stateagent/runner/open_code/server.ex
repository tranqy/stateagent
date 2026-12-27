defmodule Stateagent.Runner.OpenCode.Server do
  @moduledoc """
  Owns the optional local `opencode serve` process used by the OpenCode runner.

  A server already listening on the configured address is treated as external:
  Stateagent may use it, but will never stop it. When Stateagent launches the
  process itself, ownership is visible through `status/0` and `stop/0` shuts
  down that exact process tree.
  """

  # Shutdown may have to wait out a launch in progress and then the reap.
  use GenServer, shutdown: 10_000

  alias Stateagent.ProcessTree

  @default_host "127.0.0.1"
  @default_port 4096
  @default_start_timeout_ms 5_000
  @topic "opencode_server"

  defstruct [:port, :os_pid, :started_at, :host, :tcp_port, :command, :start_timeout_ms]

  @type status :: %{
          state: :stopped | :external | :owned,
          url: String.t(),
          pid: pos_integer() | nil
        }

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Ensures a server is reachable, launching an app-owned one if necessary."
  @spec ensure_available() :: {:ok, status()} | {:error, term()}
  def ensure_available(server \\ __MODULE__),
    do: GenServer.call(server, :ensure_available, 10_000)

  @doc "Returns whether the reachable server is app-owned, external, or stopped."
  @spec status() :: status()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc "Stops the server only when it was launched by this app."
  @spec stop() :: :ok | {:error, :not_owned}
  def stop(server \\ __MODULE__), do: GenServer.call(server, :stop, 10_000)

  @doc "Subscribes the caller to ownership/status changes."
  def subscribe, do: Phoenix.PubSub.subscribe(Stateagent.PubSub, @topic)

  @impl true
  def init(opts) do
    # Without this a supervisor shutdown skips terminate/2 and leaves the
    # launched server running.
    Process.flag(:trap_exit, true)
    config = Application.get_env(:stateagent, __MODULE__, [])
    opts = Keyword.merge(config, opts)
    host = Keyword.get(opts, :host, @default_host)
    tcp_port = Keyword.get(opts, :port, @default_port)

    command =
      Keyword.get(opts, :command, {
        "opencode",
        ["serve", "--hostname", host, "--port", Integer.to_string(tcp_port), "--print-logs"]
      })

    {:ok,
     %__MODULE__{
       host: host,
       tcp_port: tcp_port,
       command: command,
       start_timeout_ms: Keyword.get(opts, :start_timeout_ms, @default_start_timeout_ms)
     }}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, current_status(state), state}

  def handle_call(:ensure_available, _from, state) do
    cond do
      owned_and_available?(state) ->
        {:reply, {:ok, status(:owned, state)}, state}

      available?(state) ->
        state = clear_dead_port(state)
        result = {:ok, status(:external, state)}
        broadcast(elem(result, 1))
        {:reply, result, state}

      true ->
        case launch(state) do
          {:ok, state} ->
            result = {:ok, status(:owned, state)}
            broadcast(elem(result, 1))
            {:reply, result, state}

          {:error, reason, state} ->
            broadcast(status(:stopped, state))
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call(:stop, _from, %{port: nil} = state) do
    reply = if available?(state), do: {:error, :not_owned}, else: :ok
    {:reply, reply, state}
  end

  def handle_call(:stop, _from, state) do
    state = stop_owned(state)
    broadcast(status(:stopped, state))
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({port, {:exit_status, _status}}, %{port: port} = state) do
    state = %{state | port: nil, os_pid: nil, started_at: nil}
    broadcast(current_status(state))
    {:noreply, state}
  end

  def handle_info({_port, {:data, _data}}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _state = stop_owned(state)
    :ok
  end

  defp launch(state) do
    with {executable, args} <- state.command,
         executable_path when is_binary(executable_path) <- System.find_executable(executable),
         {:ok, port, os_pid} <- open_port(executable_path, args) do
      started_at = ProcessTree.started_at(os_pid)
      state = %{state | port: port, os_pid: os_pid, started_at: started_at}

      if await_available(state) do
        {:ok, state}
      else
        {:error, :start_timeout, stop_owned(state)}
      end
    else
      nil -> {:error, :executable_not_found, state}
      error -> {:error, {:start_failed, error}, state}
    end
  rescue
    error -> {:error, {:start_failed, Exception.message(error)}, state}
  end

  defp open_port(executable_path, args) do
    port =
      Port.open(
        {:spawn_executable, executable_path},
        [:binary, :exit_status, :stderr_to_stdout, :hide, {:args, args}]
      )

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        {:ok, port, os_pid}

      nil ->
        safe_close(port)
        {:error, :process_exited}
    end
  end

  defp await_available(state) do
    deadline = System.monotonic_time(:millisecond) + state.start_timeout_ms
    await_available(state, deadline)
  end

  defp await_available(state, deadline) do
    cond do
      available?(state) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(25)
        await_available(state, deadline)
    end
  end

  defp current_status(state) do
    cond do
      owned_and_available?(state) -> status(:owned, state)
      available?(state) -> status(:external, state)
      true -> status(:stopped, state)
    end
  end

  defp owned_and_available?(%{port: port} = state),
    do: not is_nil(port) and not is_nil(Port.info(port)) and available?(state)

  defp available?(state) do
    case :gen_tcp.connect(String.to_charlist(state.host), state.tcp_port, [:binary], 100) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  defp clear_dead_port(%{port: nil} = state), do: state

  defp clear_dead_port(state) do
    if Port.info(state.port), do: state, else: %{state | port: nil, os_pid: nil, started_at: nil}
  end

  defp stop_owned(%{port: nil} = state), do: state

  defp stop_owned(state) do
    token = ProcessTree.terminate(state.os_pid, state.started_at)
    safe_close(state.port)
    ProcessTree.reap(token, 2_000)
    %{state | port: nil, os_pid: nil, started_at: nil}
  rescue
    _error -> %{state | port: nil, os_pid: nil, started_at: nil}
  end

  defp safe_close(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp status(kind, state) do
    %{state: kind, url: "http://#{state.host}:#{state.tcp_port}", pid: owned_pid(kind, state)}
  end

  defp owned_pid(:owned, state), do: state.os_pid
  defp owned_pid(_kind, _state), do: nil

  defp broadcast(status),
    do: Phoenix.PubSub.broadcast(Stateagent.PubSub, @topic, {:opencode_server, status})
end
