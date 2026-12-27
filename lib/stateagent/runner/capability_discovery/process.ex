defmodule Stateagent.Runner.CapabilityDiscovery.Process do
  @moduledoc """
  Injectable, bounded boundary for short read-only CLI capability probes.

  The real implementation uses a monitored worker that owns the Port. The
  worker registers the OS process immediately with `Stateagent.Cancel`, caps
  both individual lines and aggregate output, and enforces one monotonic
  deadline. It also monitors its caller: cancellation or owner death therefore
  runs the same process-tree TERM/close/reap cleanup as timeout and normal exit.

  Test doubles retain the small `run/3` contract and may ignore the additional
  bound options.
  """

  alias Stateagent.Cancel
  alias Stateagent.ProcessTree

  @default_timeout 3_000
  @default_max_line_bytes 64 * 1024
  @default_max_output_bytes 256 * 1024
  @default_cleanup_grace 200

  @type result :: %{status: non_neg_integer(), stdout: binary()}

  @callback run(String.t(), [String.t()], keyword()) :: {:ok, result()} | {:error, term()}

  @doc "Runs a CLI probe within explicit time and output bounds."
  @spec run(String.t(), [String.t()], keyword()) :: {:ok, result()} | {:error, term()}
  def run(executable, args, opts \\ []) do
    with path when is_binary(path) <- System.find_executable(executable),
         :ok <- validate_bounds(opts) do
      run_worker(path, args, opts)
    else
      nil -> {:error, {:executable_not_found, executable}}
      {:error, _reason} = error -> error
    end
  rescue
    error -> {:error, {:process_probe_failed, Exception.message(error)}}
  end

  defp run_worker(path, args, opts) do
    owner = self()
    result_ref = make_ref()

    {_pid, monitor_ref} =
      spawn_monitor(fn ->
        result = execute(owner, path, args, opts)
        send(owner, {result_ref, result})
      end)

    receive do
      {^result_ref, result} ->
        Process.demonitor(monitor_ref, [:flush])
        result

      {:DOWN, ^monitor_ref, :process, _pid, reason} ->
        {:error, {:process_probe_failed, reason}}
    end
  end

  defp execute(owner, path, args, opts) do
    owner_ref = Process.monitor(owner)

    case open(path, args, opts) do
      {:ok, port, os_pid} ->
        cancel_id = Keyword.get_lazy(opts, :cancel_id, &cancel_id/0)
        label = "capability-probe:#{Path.basename(path)}:#{os_pid || "exited"}"
        started_at = Cancel.register_tree(cancel_id, label, os_pid, fn -> safe_close(port) end)

        try do
          notify(opts, :on_spawn, os_pid)
          receive_output(port, owner_ref, opts)
        after
          cleanup(port, os_pid, started_at, opts)
          Cancel.unregister(cancel_id)
          notify(opts, :on_cleanup, os_pid)
          Process.demonitor(owner_ref, [:flush])
        end

      {:error, _reason} = error ->
        Process.demonitor(owner_ref, [:flush])
        error
    end
  rescue
    error -> {:error, {:process_probe_failed, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:process_probe_failed, reason}}
  end

  defp open(path, args, opts) do
    port =
      Port.open(
        {:spawn_executable, path},
        [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          :hide,
          {:args, args},
          {:env, Keyword.get(opts, :env, [])}
        ]
      )

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> {:ok, port, os_pid}
      # A very short-lived probe can exit before `Port.info/2` observes its OS
      # pid while its data/exit messages are already queued for this owner.
      # There is no live child left to register, but we must still consume and
      # return that exact output/status.
      nil -> {:ok, port, nil}
    end
  rescue
    error -> {:error, {:process_probe_spawn_failed, Exception.message(error)}}
  end

  defp receive_output(port, owner_ref, opts) do
    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :probe_timeout, @default_timeout)

    do_receive_output(port, owner_ref, deadline, opts, "", 0)
  end

  defp do_receive_output(port, owner_ref, deadline, opts, output, pending_line_bytes) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} when is_binary(chunk) ->
        with {:ok, pending_line_bytes} <-
               validate_line_lengths(pending_line_bytes, chunk, opts),
             {:ok, output} <- append_output(output, chunk, opts) do
          do_receive_output(port, owner_ref, deadline, opts, output, pending_line_bytes)
        else
          {:error, {:line_limit, maximum}} ->
            {:error, {:process_probe_line_limit, maximum, capped_output(output, chunk, opts)}}

          {:error, reason} ->
            {:error, reason}
        end

      {^port, {:exit_status, status}} ->
        {:ok, %{status: status, stdout: output}}

      {:DOWN, ^owner_ref, :process, _owner, reason} ->
        {:error, {:process_probe_owner_down, reason}}
    after
      remaining -> {:error, {:process_probe_timeout, output}}
    end
  end

  defp validate_line_lengths(pending_line_bytes, chunk, opts) do
    maximum = Keyword.get(opts, :max_line_bytes, @default_max_line_bytes)
    parts = :binary.split(chunk, "\n", [:global])

    lengths =
      case parts do
        [part] -> [pending_line_bytes + byte_size(part)]
        [first | rest] -> [pending_line_bytes + byte_size(first) | Enum.map(rest, &byte_size/1)]
      end

    if Enum.any?(lengths, &(&1 > maximum)) do
      {:error, {:line_limit, maximum}}
    else
      {:ok, List.last(lengths)}
    end
  end

  defp append_output(output, chunk, opts) do
    maximum = Keyword.get(opts, :max_output_bytes, @default_max_output_bytes)

    if byte_size(output) + byte_size(chunk) <= maximum do
      {:ok, output <> chunk}
    else
      {:error, {:process_probe_output_limit, maximum, capped_output(output, chunk, opts)}}
    end
  end

  defp capped_output(output, chunk, opts) do
    maximum = Keyword.get(opts, :max_output_bytes, @default_max_output_bytes)
    remaining = max(maximum - byte_size(output), 0)
    output <> binary_part(chunk, 0, min(byte_size(chunk), remaining))
  end

  defp cleanup(port, os_pid, started_at, opts) do
    token = ProcessTree.terminate(os_pid, started_at)
    safe_close(port)
    ProcessTree.reap(token, Keyword.get(opts, :cleanup_grace, @default_cleanup_grace))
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
    opts_with_defaults(opts)
    |> Enum.reduce_while(:ok, fn {name, value}, :ok ->
      if is_integer(value) and value > 0,
        do: {:cont, :ok},
        else: {:halt, {:error, {:invalid_process_probe_bound, name, value}}}
    end)
  end

  defp opts_with_defaults(opts) do
    [
      probe_timeout: Keyword.get(opts, :probe_timeout, @default_timeout),
      max_line_bytes: Keyword.get(opts, :max_line_bytes, @default_max_line_bytes),
      max_output_bytes: Keyword.get(opts, :max_output_bytes, @default_max_output_bytes),
      cleanup_grace: Keyword.get(opts, :cleanup_grace, @default_cleanup_grace)
    ]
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
