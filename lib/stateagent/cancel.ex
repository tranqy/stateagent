defmodule Stateagent.Cancel do
  @moduledoc """
  Graceful-cancel hooks: a per-session registry of OS-level kill handles
  and the dispatcher `Stateagent.Agent.Session` runs around its brutal
  kill.

  `Task.shutdown(task, :brutal_kill)` only reaches BEAM processes. Work a
  tool or runner does at the OS level — the bash tool's shell process
  tree today, a Phase 4 Port adapter's claude/codex child process later —
  survives it (an Erlang port neither kills nor signals its OS child on
  close or owner death), which is how cancelled sessions orphan processes
  that keep running and billing. This module is the escape hatch: while
  such work is live, its owner registers a `Stateagent.Cancel.Handle`
  under the session id; the Session signals every registered handle
  BEFORE brutal-killing the turn task and reaps the survivors afterwards.

  ## The cancel sequence (as driven by the Session)

      tokens = Cancel.stop_session(session_id)   # graceful: SIGTERM every tree
      Task.shutdown(task, :brutal_kill)          # the fallback, unchanged
      Cancel.reap(tokens, grace_ms)              # bounded wait, then SIGKILL

  The interleaving is deliberate:

    * `stop_session/1` must run while the turn task still lives, because
      a handle's `:stop` snapshots its tree while the root is alive — once
      the root dies, orphaned children re-parent to pid 1 and a walk from
      the root can no longer find them.
    * the brutal kill must land BEFORE the grace wait, so the loop cannot
      observe its dying tool, emit a tool result, and start another LLM
      round in the middle of a cancel.

  ## Registration discipline

  Register the handle as soon as the OS work exists (and keep `:stop`
  tolerant of a target that died meanwhile) — the invariant is "saw the
  handle ⇒ the work is killable", the same register-before-announce
  discipline the permission gate applies to `permission.check`. Handles
  are registered from the tool/runner's own process, so a brutally killed
  task chain cleans its entries up automatically (the registry monitors
  its registrants); well-behaved tools still unregister in an `after` on
  normal completion.

  Entries live in `Stateagent.CancelRegistry` (a `:duplicate`-key
  `Registry`), keyed by session id; a session may hold several handles at
  once (parallel tools, a runner port plus a tool tree).

  No events are emitted here by design: `session.ended` with
  `"reason" => "cancelled"` remains the single cancel marker on the spine.
  """

  alias Stateagent.Cancel.Handle
  alias Stateagent.ProcessTree

  @registry Stateagent.CancelRegistry
  @poll_interval_ms 20

  @doc """
  Registers `handle` for `session_id` from the calling process. The entry
  disappears when the calling process dies; `unregister/1` removes it on
  normal completion.
  """
  @spec register(String.t(), Handle.t()) :: :ok
  def register(session_id, %Handle{} = handle) when is_binary(session_id) do
    {:ok, _pid} = Registry.register(@registry, session_id, handle)
    :ok
  end

  @doc """
  Registers a handle for the process tree of `os_pid`, which the calling
  process just spawned, and returns the tree's start time for
  `Stateagent.ProcessTree.terminate/2`. `after_stop` runs once the tree was
  signalled, e.g. to close its port.

  Reading the start time takes a moment, so a first handle that reads it when
  stopped covers the gap. The second replaces it, because later the pid may
  belong to another process. A `nil` start time (the process is already gone,
  or `ps` cannot run) makes a handle that signals nothing.

  Both are registered for a moment, so that a cancel always finds one. A cancel
  in that moment sends the tree SIGTERM twice.
  """
  @spec register_tree(String.t(), String.t(), ProcessTree.os_pid() | nil, (-> term())) ::
          ProcessTree.started_at() | nil
  def register_tree(session_id, label, os_pid, after_stop \\ fn -> :ok end) do
    provisional = tree_handle(label, os_pid, after_stop, &ProcessTree.started_at/1)
    register(session_id, provisional)
    started_at = ProcessTree.started_at(os_pid)
    register(session_id, tree_handle(label, os_pid, after_stop, fn _os_pid -> started_at end))
    Registry.unregister_match(@registry, session_id, provisional)
    started_at
  end

  defp tree_handle(label, os_pid, after_stop, started_at) do
    %Handle{
      label: label,
      stop: fn ->
        token = ProcessTree.terminate(os_pid, started_at.(os_pid))
        after_stop.()
        token
      end,
      alive?: &ProcessTree.alive?/1,
      kill: &ProcessTree.kill/1
    }
  end

  @doc "Removes the calling process' handle(s) for `session_id`."
  @spec unregister(String.t()) :: :ok
  def unregister(session_id) do
    Registry.unregister(@registry, session_id)
    :ok
  end

  @doc "The handles currently registered for `session_id`."
  @spec lookup(String.t()) :: [Handle.t()]
  def lookup(session_id) do
    @registry |> Registry.lookup(session_id) |> Enum.map(&elem(&1, 1))
  end

  @doc """
  Graceful phase of a cancel: invokes `:stop` on every handle registered
  for `session_id` and returns `{handle, token}` pairs for `reap/2`.
  A raising handle forfeits its token — it never derails the cancel.
  """
  @spec stop_session(String.t()) :: [{Handle.t(), term()}]
  def stop_session(session_id) do
    for handle <- lookup(session_id) do
      {handle, safely(fn -> handle.stop.() end, nil)}
    end
  end

  @doc """
  Like `stop_session/1`, but only for the handles `owner` registered, except
  those in `already_stopped`.
  """
  @spec stop_owner(String.t(), pid(), [Handle.t()]) :: [{Handle.t(), term()}]
  def stop_owner(session_id, owner, already_stopped \\ []) do
    for {^owner, handle} <- Registry.lookup(@registry, session_id),
        handle not in already_stopped do
      {handle, safely(fn -> handle.stop.() end, nil)}
    end
  end

  @doc """
  Stops a task and the OS work it registered: signals its handles while it
  still lives, gives it `drain_ms` to reach a safe point, kills it, then reaps.
  The same order as a session cancel, for one task. Handles registered
  meanwhile are signalled just before the kill. The others are not signalled
  again: some programs take a second SIGTERM as "quit without cleaning up".
  """
  @spec stop_task(String.t(), pid(), non_neg_integer(), non_neg_integer()) :: :ok
  def stop_task(session_id, pid, drain_ms, grace_ms) do
    ref = Process.monitor(pid)
    tokens = stop_owner(session_id, pid)

    late_tokens =
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> []
      after
        drain_ms ->
          late_tokens = stop_owner(session_id, pid, Enum.map(tokens, &elem(&1, 0)))
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> late_tokens
          end
      end

    reap(tokens ++ late_tokens, grace_ms)
  end

  @doc """
  Ties the calling task to `owner`: if `owner` dies first, the task and its
  OS work are stopped with `stop_task/4`. For tasks started unlinked, which
  would otherwise run on after the process that wanted their result.
  """
  @spec stop_with_owner(String.t(), pid(), non_neg_integer(), non_neg_integer()) :: :ok
  def stop_with_owner(session_id, owner, drain_ms, grace_ms) do
    task = self()

    {:ok, _guard} =
      Task.Supervisor.start_child(Stateagent.ToolTaskSupervisor, fn ->
        task_ref = Process.monitor(task)
        owner_ref = Process.monitor(owner)

        receive do
          {:DOWN, ^task_ref, :process, _pid, _reason} ->
            :ok

          {:DOWN, ^owner_ref, :process, _pid, _reason} ->
            stop_task(session_id, task, drain_ms, grace_ms)
        end
      end)

    :ok
  end

  @doc """
  Waits up to `grace_ms` for every stopped handle to report dead
  (`:alive?` on its token), then escalates with `:kill` on the survivors.
  Bounded by construction: a hung or lying handle costs at most the grace
  window, never the cancel.
  """
  @spec reap([{Handle.t(), term()}], timeout()) :: :ok
  def reap(entries, grace_ms) when is_list(entries) do
    deadline = System.monotonic_time(:millisecond) + grace_ms
    do_reap(entries, deadline)
  end

  defp do_reap([], _deadline), do: :ok

  defp do_reap(entries, deadline) do
    live =
      Enum.filter(entries, fn {handle, token} ->
        safely(fn -> handle.alive?.(token) end, false)
      end)

    cond do
      live == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Enum.each(live, fn {handle, token} ->
          safely(fn -> handle.kill.(token) end, :ok)
        end)

        :ok

      true ->
        Process.sleep(@poll_interval_ms)
        do_reap(live, deadline)
    end
  end

  defp safely(fun, fallback) do
    fun.()
  rescue
    _ -> fallback
  catch
    :exit, _ -> fallback
    :throw, _ -> fallback
  end
end
