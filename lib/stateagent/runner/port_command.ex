defmodule Stateagent.Runner.PortCommand do
  @moduledoc """
  `Port`-backed command execution for external runner CLIs.

  Output is delivered one raw line at a time. The OS child is registered with
  `Stateagent.Cancel` immediately after spawn so cancelling the owning turn
  also terminates the complete external process tree.

  The runner is bounded like `Stateagent.Runner.CapabilityDiscovery.Process`:
  a spec may carry `:turn_deadline_ms` (one monotonic deadline for the whole
  child run) and a single unterminated line is capped so a CLI that streams
  without newlines cannot balloon memory. Every return from `run/2` — normal
  exit, deadline, output cap, a raising callback — ends the OS process tree,
  never just the port, and records it on the event spine (`os.spawned`,
  `os.reaped`). A task killed outright records no `os.reaped`; its tree is
  stopped through the `Cancel` handle or found again by
  `Stateagent.ProcessLedger`.

  A CLI can exit and leave background processes behind. Those cannot be found
  once their parent is gone (see `Stateagent.ProcessTree`), so they keep
  running. When the run was cut short, and the tree's end could therefore not
  be checked, no `os.reaped` is recorded.
  """

  @behaviour Stateagent.Runner.Command

  alias Stateagent.Cancel
  alias Stateagent.Events
  alias Stateagent.ProcessTree

  @max_line_bytes 4 * 1024 * 1024
  @max_pending_line_bytes @max_line_bytes
  @spawn_cleanup_grace 200

  @impl true
  def run(spec, on_line) when is_map(spec) and is_function(on_line, 1) do
    executable = Map.fetch!(spec, :executable)

    with :ok <- validate_cd(Map.get(spec, :cd)),
         {:ok, executable_path} <- find_executable(executable),
         {:ok, port} <- open(executable_path, spec),
         {:ok, os_pid} <- os_pid(port) do
      session_id = Map.fetch!(spec, :session_id)
      spawn_id = Ecto.UUID.generate()
      label = "runner:#{executable}:#{os_pid}"
      started_at = Cancel.register_tree(session_id, label, os_pid, fn -> safe_close(port) end)

      outcome =
        try do
          record_spawn(session_id, spawn_id, executable, os_pid, started_at, spec)
          receive_output(port, on_line, "", deadline(spec))
        rescue
          error -> {:error, {:command_failed, Exception.message(error)}}
        catch
          _kind, reason -> {:error, {:command_failed, reason}}
        end

      gone? = finish(outcome, os_pid, started_at, port)
      Cancel.unregister(session_id)
      if gone?, do: emit_reaped(session_id, spawn_id, executable, os_pid, outcome)

      outcome
    end
  rescue
    error -> {:error, {:command_failed, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:command_failed, reason}}
  end

  defp find_executable(executable) do
    case System.find_executable(executable) do
      nil -> {:error, {:executable_not_found, executable}}
      path -> {:ok, path}
    end
  end

  defp validate_cd(nil), do: :ok

  defp validate_cd(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, access: access}} when access in [:read, :read_write] ->
        :ok

      {:ok, %File.Stat{type: :directory}} ->
        {:error, {:invalid_working_directory, path, :inaccessible}}

      {:ok, _stat} ->
        {:error, {:invalid_working_directory, path, :not_directory}}

      {:error, reason} ->
        {:error, {:invalid_working_directory, path, reason}}
    end
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        {:ok, pid}

      nil ->
        safe_close(port)
        {:error, :process_exited_before_registration}
    end
  end

  defp open(executable_path, spec) do
    {port_executable, args} = port_command(executable_path, Map.fetch!(spec, :args), spec)

    options = [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      :hide,
      {:args, args},
      {:line, @max_line_bytes}
    ]

    options = maybe_put_option(options, :cd, Map.get(spec, :cd))
    options = maybe_put_option(options, :env, Map.get(spec, :env))

    {:ok, Port.open({:spawn_executable, port_executable}, options)}
  rescue
    error -> {:error, {:spawn_failed, Exception.message(error)}}
  end

  # An Erlang Port keeps its child's stdin pipe open for the lifetime of the
  # process. Some non-interactive CLIs (including Codex and Claude) detect
  # that pipe and wait for additional input even when their prompt was passed
  # as an argument, parking the turn forever. Specs therefore default to
  # `stdin: :null`; a spec may opt back in with `stdin: :inherit`. Redirect
  # only stdin through a fixed shell wrapper; argv remains positional and is
  # never interpolated into shell source.
  defp port_command(executable_path, args, spec) do
    if Map.get(spec, :stdin, :null) == :null do
      shell = System.find_executable("sh") || "/bin/sh"
      {shell, ["-c", ~s(exec "$@" </dev/null), "stateagent", executable_path | args]}
    else
      {executable_path, args}
    end
  end

  defp maybe_put_option(options, _key, nil), do: options
  defp maybe_put_option(options, key, value), do: [{key, value} | options]

  defp deadline(spec) do
    case Map.get(spec, :turn_deadline_ms) do
      nil -> :infinity
      ms when is_integer(ms) and ms > 0 -> System.monotonic_time(:millisecond) + ms
    end
  end

  # The deadline is checked before every receive: `after 0` still takes a
  # message that is already queued, so it never fires under steady output.
  defp receive_output(port, on_line, pending, deadline) do
    case deadline_remaining(deadline) do
      0 -> {:error, :deadline_exceeded}
      remaining -> receive_output(port, on_line, pending, deadline, remaining)
    end
  end

  defp receive_output(port, on_line, pending, deadline, remaining) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        on_line.(pending <> line <> "\n")
        receive_output(port, on_line, "", deadline)

      {^port, {:data, {:noeol, chunk}}} ->
        pending = pending <> chunk

        if byte_size(pending) > @max_pending_line_bytes,
          do: {:error, {:line_limit_exceeded, @max_pending_line_bytes}},
          else: receive_output(port, on_line, pending, deadline)

      {^port, {:exit_status, status}} ->
        if pending != "", do: on_line.(pending)
        {:ok, status}
    after
      remaining -> {:error, :deadline_exceeded}
    end
  end

  defp deadline_remaining(:infinity), do: :infinity

  defp deadline_remaining(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Runs on every exit path of run/2 and returns whether the child is known to
  # be gone. After an exit status it is, and its pid may already be someone
  # else's, so nothing is signalled. Otherwise the CLI must not outlive the
  # turn: signal the tree while its root lives, close the port, then bound the
  # wait for the tree to die and SIGKILL survivors.
  defp finish({:ok, _status}, _os_pid, _started_at, port) do
    safe_close(port)
    true
  end

  defp finish({:error, _reason}, os_pid, started_at, port) do
    token = ProcessTree.terminate(os_pid, started_at)
    safe_close(port)
    # An exit status still in the mailbox says the same as one received above.
    exited? = flush_port(port, false)
    ProcessTree.reap(token, @spawn_cleanup_grace) == :dead or exited?
  end

  # Returns whether an exit status was among the discarded messages.
  defp flush_port(port, exited?) do
    receive do
      {^port, {:exit_status, _status}} -> flush_port(port, true)
      {^port, _message} -> flush_port(port, exited?)
    after
      0 -> exited?
    end
  end

  # `started_at` lets the ledger tell this process from a later one that
  # reuses its pid.
  defp record_spawn(session_id, spawn_id, executable, os_pid, started_at, spec) do
    payload = %{
      "os_pid" => os_pid,
      "executable" => executable,
      "started_at" => started_at
    }

    _ =
      Events.emit(session_id, "os.spawned", payload,
        event_id: spawn_id,
        causation_id: Map.get(spec, :causation_id),
        provenance:
          Events.provenance(:harness, "port_command",
            executor: Events.actor(:os, spawn_actor_id(executable, os_pid))
          )
      )

    :ok
  end

  # Closes the spawn record, so the ledger never acts on it again.
  defp emit_reaped(session_id, spawn_id, executable, os_pid, outcome) do
    payload =
      Map.merge(reaped_payload(outcome), %{
        "os_pid" => os_pid,
        "executable" => executable,
        "spawn_event_id" => spawn_id
      })

    _ =
      Events.emit(session_id, "os.reaped", payload,
        provenance:
          Events.provenance(:harness, "port_command",
            executor: Events.actor(:os, spawn_actor_id(executable, os_pid))
          )
      )

    :ok
  end

  defp reaped_payload({:ok, status}) do
    %{"outcome" => "exited", "exit_status" => status}
  end

  defp reaped_payload({:error, :deadline_exceeded}), do: %{"outcome" => "deadline_exceeded"}

  defp reaped_payload({:error, {:line_limit_exceeded, _maximum}}) do
    %{"outcome" => "line_limit_exceeded"}
  end

  defp reaped_payload({:error, {:command_failed, _reason}}), do: %{"outcome" => "command_failed"}

  defp spawn_actor_id(executable, os_pid), do: "#{executable}:#{os_pid}"

  defp safe_close(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
