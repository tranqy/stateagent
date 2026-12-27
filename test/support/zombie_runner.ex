defmodule Stateagent.Test.ZombieRunner do
  @moduledoc false

  # Simulates a turn task that dies while its external CLI tree lives on:
  # first turn spawns a real detached OS sleeper, records it on the event
  # spine the way `Stateagent.Runner.PortCommand` does, then parks until the
  # test tells it to crash (so the task's own Cancel registrations and any
  # after-cleanup vanish with it, exactly like a brutally killed loop).

  @behaviour Stateagent.Runner

  alias Stateagent.Events

  @impl true
  def capabilities(opts), do: Stateagent.Test.OpaqueRunner.capabilities(opts)

  @impl true
  def first_turn(_prompt, opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    test_pid = Keyword.fetch!(opts, :test_pid)

    sh = System.find_executable("sh")

    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        :hide,
        args: ["-c", "sleep 500"]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)

    {:ok, _event} =
      Events.emit(session_id, "os.spawned", %{
        "os_pid" => os_pid,
        "executable" => "sleep",
        "started_at" => Stateagent.ProcessTree.started_at(os_pid)
      })

    send(test_pid, {:zombie_spawned, os_pid, self()})

    receive do
      :crash -> raise "zombie turn crashed"
    end
  end

  @impl true
  def continue_turn(_state, _user_message, _opts), do: {:error, :unsupported}

  @impl true
  def recoverable?(_reason), do: false
end
