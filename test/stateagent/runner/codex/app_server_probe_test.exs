defmodule Stateagent.Runner.Codex.AppServerProbeTest do
  use ExUnit.Case, async: false

  import Stateagent.Test.OSHelpers

  alias Stateagent.Runner.Codex.AppServerProbe

  test "bounds total input by line count and reaps the app-server" do
    test_pid = self()
    executable = probe_script(noisy_body())

    assert {:error, {:app_server_input_limit, :lines, lines}} =
             AppServerProbe.models(
               codex_executable: executable,
               probe_timeout: 1_000,
               probe_max_lines: 3,
               probe_max_total_bytes: 4_096,
               cleanup_grace: 20,
               on_spawn: fn os_pid -> send(test_pid, {:spawned, os_pid}) end,
               on_cleanup: fn os_pid -> send(test_pid, {:cleaned, os_pid}) end
             )

    assert length(lines) == 3
    assert_received {:spawned, os_pid}
    assert_received {:cleaned, ^os_pid}
    refute os_alive?(os_pid)
  end

  test "bounds total input bytes independently of the per-line cap" do
    executable = probe_script(noisy_body())

    assert {:error, {:app_server_input_limit, :bytes, lines}} =
             AppServerProbe.models(
               codex_executable: executable,
               probe_timeout: 1_000,
               probe_max_line_bytes: 1_024,
               probe_max_lines: 100,
               probe_max_total_bytes: 100,
               cleanup_grace: 20
             )

    assert IO.iodata_length(lines) <= 100
  end

  test "owner death cleans up an app-server probe" do
    test_pid = self()
    executable = probe_script("trap '' TERM\nwhile :; do read line; done")

    owner =
      spawn(fn ->
        AppServerProbe.models(
          codex_executable: executable,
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

  @tag :tmp_dir
  test "cleanup does not signal a pid that now belongs to someone else", %{tmp_dir: dir} do
    script_ps(dir)
    hold_ps(dir)
    executable = probe_script(background_child_command(dir))

    task =
      Task.async(fn ->
        AppServerProbe.models(
          codex_executable: executable,
          probe_timeout: 1_500,
          cleanup_grace: 50
        )
      end)

    stranger = reuse_root_pid(dir)

    assert {:error, {:app_server_timeout, _lines}} = Task.await(task, 10_000)
    assert os_alive?(stranger)
  end

  # The selection fingerprint covers the raw observation. If two probes of an
  # unchanged Codex differ, an operator's approval never matches the launch.
  test "leaves out notifications, which differ on every run" do
    [first, second] =
      for emitted_at <- [1_000, 2_000] do
        executable =
          probe_script("""
          read line
          echo '{"id":1,"result":{"userAgent":"codex-test"}}'
          echo '{"method":"status/changed","params":{},"emittedAtMs":#{emitted_at}}'
          read line
          read line
          echo '{"id":2,"result":{"data":[{"id":"gpt-test"}]}}'
          """)

        assert {:ok, result} = AppServerProbe.models(codex_executable: executable)
        result
      end

    assert first == second
    assert first.raw.model_list == %{"data" => [%{"id" => "gpt-test"}]}
  end

  test "a failed probe leaves out notifications too" do
    [first, second] =
      for emitted_at <- [1_000, 2_000] do
        executable =
          probe_script("""
          read line
          echo '{"id":1,"result":{"userAgent":"codex-test"}}'
          echo '{"method":"status/changed","params":{},"emittedAtMs":#{emitted_at}}'
          read line
          read line
          echo '{"id":2,"error":{"message":"no models"}}'
          """)

        AppServerProbe.models(codex_executable: executable)
      end

    assert first == second

    assert {:error, {:model_list_error, %{"message" => "no models"}, [_initialize, _models]}} =
             first
  end

  defp noisy_body do
    """
    read line
    echo '{"id":1,"result":{"userAgent":"codex-test"}}'
    read line
    read line
    trap '' TERM
    while :; do echo '{"noise":"12345678901234567890"}'; done
    """
  end

  defp probe_script(body) do
    directory =
      Path.join(
        System.tmp_dir!(),
        "stateagent-app-server-probe-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    path = Path.join(directory, "fake-codex")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm_rf!(directory) end)
    path
  end
end
