defmodule Stateagent.Runner.CapabilityDiscovery.ProcessTest do
  use ExUnit.Case, async: false

  import Stateagent.Test.OSHelpers

  alias Stateagent.Cancel
  alias Stateagent.Runner.CapabilityDiscovery.Process, as: CapabilityProcess

  test "returns combined output and the exact exit status" do
    assert {:ok, %{status: 7, stdout: "version output\nwarning output\n"}} =
             CapabilityProcess.run("sh", [
               "-c",
               "echo 'version output'; echo 'warning output' >&2; exit 7"
             ])

    assert {:ok, %{status: 0, stdout: "unterminated"}} =
             CapabilityProcess.run("sh", ["-c", "printf unterminated"])
  end

  test "times out a hung probe and reaps its registered process tree" do
    test_pid = self()
    cancel_id = cancel_id()

    assert {:error, {:process_probe_timeout, ""}} =
             CapabilityProcess.run("sh", ["-c", hanging_command()],
               cancel_id: cancel_id,
               probe_timeout: 30,
               cleanup_grace: 20,
               on_spawn: fn os_pid ->
                 send(test_pid, {:spawned, os_pid, Cancel.lookup(cancel_id)})
               end,
               on_cleanup: fn os_pid -> send(test_pid, {:cleaned, os_pid}) end
             )

    assert_received {:spawned, os_pid, [_handle]}
    assert_received {:cleaned, ^os_pid}
    refute os_alive?(os_pid)
    assert Cancel.lookup(cancel_id) == []
  end

  test "caps aggregate output and still cleans up the noisy child" do
    test_pid = self()

    assert {:error, {:process_probe_output_limit, 64, output}} =
             CapabilityProcess.run("sh", ["-c", "exec yes x"],
               probe_timeout: 1_000,
               max_line_bytes: 32,
               max_output_bytes: 64,
               cleanup_grace: 20,
               on_spawn: fn os_pid -> send(test_pid, {:spawned, os_pid}) end,
               on_cleanup: fn os_pid -> send(test_pid, {:cleaned, os_pid}) end
             )

    assert byte_size(output) == 64
    assert_received {:spawned, os_pid}
    assert_received {:cleaned, ^os_pid}
    refute os_alive?(os_pid)
  end

  test "owner death triggers cleanup without leaving the Port child orphaned" do
    test_pid = self()

    owner =
      spawn(fn ->
        CapabilityProcess.run("sh", ["-c", hanging_command()],
          probe_timeout: 30_000,
          cleanup_grace: 20,
          on_spawn: fn os_pid -> send(test_pid, {:owner_probe_spawned, os_pid}) end,
          on_cleanup: fn os_pid -> send(test_pid, {:owner_probe_cleaned, os_pid}) end
        )
      end)

    owner_ref = Process.monitor(owner)
    assert_receive {:owner_probe_spawned, os_pid}, 1_000
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 1_000
    assert_receive {:owner_probe_cleaned, ^os_pid}, 1_000
    refute os_alive?(os_pid)
  end

  test "rejects an overlong individual line within the aggregate cap" do
    assert {:error, {:process_probe_line_limit, 16, output}} =
             CapabilityProcess.run("sh", ["-c", "printf '%100s\\n' x"],
               max_line_bytes: 16,
               max_output_bytes: 64
             )

    assert byte_size(output) <= 64
  end

  @tag :tmp_dir
  test "cleanup does not signal a pid that now belongs to someone else", %{tmp_dir: dir} do
    script_ps(dir)
    hold_ps(dir)
    args = ["-c", background_child_command(dir)]

    task =
      Task.async(fn ->
        CapabilityProcess.run("bash", args, probe_timeout: 1_500, cleanup_grace: 50)
      end)

    stranger = reuse_root_pid(dir)

    assert {:error, {:process_probe_timeout, _output}} = Task.await(task, 10_000)
    assert os_alive?(stranger)
  end

  defp hanging_command, do: "trap '' TERM; while :; do read line; done"

  defp cancel_id do
    "capability-process-test-#{System.unique_integer([:positive, :monotonic])}"
  end
end
