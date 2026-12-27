defmodule Stateagent.Runner.Codex.AppServerProbe do
  @moduledoc """
  Bounded JSON-RPC client for Codex app-server capability discovery.

  Only `initialize` and `model/list` are issued. The spawned app-server is
  terminated after the response (or timeout). A failed probe returns the lines it
  received, without notifications: those carry timestamps, and this output is part
  of the selection fingerprint, so an approval would never match the launch.
  """

  alias Stateagent.Cancel
  alias Stateagent.ProcessTree

  @max_line_bytes 4 * 1024 * 1024
  @max_total_bytes 8 * 1024 * 1024
  @max_lines 2_000
  @default_timeout 5_000
  @default_cleanup_grace 200

  @spec models(keyword()) :: {:ok, map()} | {:error, term()}
  def models(opts \\ []) do
    executable = Keyword.get(opts, :codex_executable, "codex")

    with path when is_binary(path) <- System.find_executable(executable),
         :ok <- validate_bounds(opts) do
      run_worker(path, opts)
    else
      nil -> {:error, {:executable_not_found, executable}}
      {:error, _reason} = error -> error
    end
  rescue
    error -> {:error, {:app_server_probe_failed, Exception.message(error)}}
  end

  defp run_worker(path, opts) do
    owner = self()
    result_ref = make_ref()

    {_pid, monitor_ref} =
      spawn_monitor(fn ->
        result = execute(owner, path, opts)
        send(owner, {result_ref, result})
      end)

    receive do
      {^result_ref, result} ->
        Process.demonitor(monitor_ref, [:flush])
        result

      {:DOWN, ^monitor_ref, :process, _pid, reason} ->
        {:error, {:app_server_probe_failed, reason}}
    end
  end

  defp execute(owner, path, opts) do
    owner_ref = Process.monitor(owner)

    case open(path, opts) do
      {:ok, port, os_pid} ->
        cancel_id = Keyword.get_lazy(opts, :cancel_id, &cancel_id/0)
        label = "capability-probe:#{Path.basename(path)}:#{os_pid || "exited"}"
        started_at = Cancel.register_tree(cancel_id, label, os_pid, fn -> safe_close(port) end)

        try do
          notify(opts, :on_spawn, os_pid)

          with :ok <- send_json(port, initialize_request()) do
            await(port, owner_ref, opts)
          end
        after
          stop(port, os_pid, started_at, opts)
          Cancel.unregister(cancel_id)
          notify(opts, :on_cleanup, os_pid)
          Process.demonitor(owner_ref, [:flush])
        end

      {:error, _reason} = error ->
        Process.demonitor(owner_ref, [:flush])
        error
    end
  rescue
    error -> {:error, {:app_server_probe_failed, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:app_server_probe_failed, reason}}
  end

  defp open(path, opts) do
    port =
      Port.open(
        {:spawn_executable, path},
        [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          :hide,
          {:args, ["app-server", "--listen", "stdio://"]},
          {:line, Keyword.get(opts, :probe_max_line_bytes, @max_line_bytes)},
          {:env, Keyword.get(opts, :env, [])}
        ]
      )

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> {:ok, port, os_pid}
      nil -> {:ok, port, nil}
    end
  rescue
    error -> {:error, {:app_server_spawn_failed, Exception.message(error)}}
  end

  defp await(port, owner_ref, opts) do
    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :probe_timeout, @default_timeout)

    state = %{lines: [], line_count: 0, total_bytes: 0, initialize: nil}
    receive_response(port, owner_ref, deadline, opts, state)
  end

  defp receive_response(port, owner_ref, deadline, opts, state) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, {:eol, line}}} ->
        with {:ok, state} <- record_line(state, line <> "\n", opts) do
          consume_line(port, owner_ref, deadline, opts, line <> "\n", state)
        end

      {^port, {:data, {:noeol, line}}} ->
        {:error,
         {:app_server_line_limit, Keyword.get(opts, :probe_max_line_bytes, @max_line_bytes),
          bounded_lines(state, line, opts)}}

      {^port, {:exit_status, status}} ->
        {:error, {:app_server_exit, status, Enum.reverse(state.lines)}}

      {:DOWN, ^owner_ref, :process, _owner, reason} ->
        {:error, {:app_server_owner_down, reason, Enum.reverse(state.lines)}}
    after
      remaining -> {:error, {:app_server_timeout, Enum.reverse(state.lines)}}
    end
  end

  defp consume_line(port, owner_ref, deadline, opts, raw, state) do
    case Jason.decode(String.trim(raw)) do
      {:ok, %{"id" => 1, "result" => result}} ->
        with :ok <- send_json(port, %{"method" => "initialized", "params" => %{}}),
             :ok <- send_json(port, model_list_request()) do
          receive_response(port, owner_ref, deadline, opts, %{state | initialize: result})
        end

      {:ok, %{"id" => 1, "error" => error}} ->
        {:error, {:initialize_error, error, Enum.reverse(state.lines)}}

      {:ok, %{"id" => 2, "result" => result}} ->
        {:ok,
         %{
           version: state.initialize && state.initialize["userAgent"],
           response: result,
           raw: %{initialize: state.initialize, model_list: result}
         }}

      {:ok, %{"id" => 2, "error" => error}} ->
        {:error, {:model_list_error, error, Enum.reverse(state.lines)}}

      _other ->
        receive_response(port, owner_ref, deadline, opts, state)
    end
  end

  defp record_line(state, raw, opts) do
    max_lines = Keyword.get(opts, :probe_max_lines, @max_lines)
    max_total_bytes = Keyword.get(opts, :probe_max_total_bytes, @max_total_bytes)
    next_count = state.line_count + 1
    next_bytes = state.total_bytes + byte_size(raw)

    cond do
      next_count > max_lines ->
        {:error, {:app_server_input_limit, :lines, Enum.reverse(state.lines)}}

      next_bytes > max_total_bytes ->
        {:error, {:app_server_input_limit, :bytes, Enum.reverse(state.lines)}}

      true ->
        {:ok,
         %{
           state
           | lines: if(notification?(raw), do: state.lines, else: [raw | state.lines]),
             line_count: next_count,
             total_bytes: next_bytes
         }}
    end
  end

  defp notification?(raw) do
    match?(
      {:ok, %{"method" => _} = message} when not is_map_key(message, "id"),
      Jason.decode(raw)
    )
  end

  defp bounded_lines(state, chunk, opts) do
    maximum = Keyword.get(opts, :probe_max_total_bytes, @max_total_bytes)
    remaining = max(maximum - state.total_bytes, 0)
    chunk = binary_part(chunk, 0, min(byte_size(chunk), remaining))
    Enum.reverse([chunk | state.lines])
  end

  defp initialize_request do
    %{
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "clientInfo" => %{"name" => "stateagent", "version" => "1"},
        "capabilities" => %{}
      }
    }
  end

  defp model_list_request do
    %{
      "id" => 2,
      "method" => "model/list",
      "params" => %{"includeHidden" => false, "limit" => 1_000}
    }
  end

  defp send_json(port, value) do
    if Port.command(port, [Jason.encode_to_iodata!(value), "\n"]),
      do: :ok,
      else: {:error, :port_closed}
  end

  defp stop(port, os_pid, started_at, opts) do
    token = ProcessTree.terminate(os_pid, started_at)
    safe_close(port)
    ProcessTree.reap(token, Keyword.get(opts, :cleanup_grace, @default_cleanup_grace))
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp safe_close(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp validate_bounds(opts) do
    [
      probe_timeout: Keyword.get(opts, :probe_timeout, @default_timeout),
      probe_max_line_bytes: Keyword.get(opts, :probe_max_line_bytes, @max_line_bytes),
      probe_max_total_bytes: Keyword.get(opts, :probe_max_total_bytes, @max_total_bytes),
      probe_max_lines: Keyword.get(opts, :probe_max_lines, @max_lines),
      cleanup_grace: Keyword.get(opts, :cleanup_grace, @default_cleanup_grace)
    ]
    |> Enum.reduce_while(:ok, fn {name, value}, :ok ->
      if is_integer(value) and value > 0,
        do: {:cont, :ok},
        else: {:halt, {:error, {:invalid_app_server_probe_bound, name, value}}}
    end)
  end

  defp cancel_id do
    "capability-probe-#{System.unique_integer([:positive, :monotonic])}"
  end

  defp notify(opts, key, os_pid) do
    case Keyword.get(opts, key) do
      callback when is_function(callback, 1) -> callback.(os_pid)
      _other -> :ok
    end
  end
end
