defmodule Stateagent.Runner.OpenCode.ServerTest do
  use ExUnit.Case, async: false

  import Stateagent.Test.OSHelpers

  alias Stateagent.Runner.OpenCode.Server

  test "starts, reports, and stops an app-owned server" do
    tcp_port = free_port()

    pid =
      start_supervised!(
        {Server,
         name: nil, port: tcp_port, start_timeout_ms: 9_000, command: loopback_listener(tcp_port)}
      )

    assert %{state: :stopped} = Server.status(pid)
    assert {:ok, %{state: :owned, pid: os_pid}} = Server.ensure_available(pid)
    assert is_integer(os_pid)
    assert %{state: :owned, pid: ^os_pid} = Server.status(pid)

    assert :ok = Server.stop(pid)
    assert %{state: :stopped, pid: nil} = Server.status(pid)
    assert Process.alive?(pid)
  end

  test "a supervisor shutdown stops the app-owned server" do
    tcp_port = free_port()

    pid =
      start_supervised!(
        {Server,
         name: nil, port: tcp_port, start_timeout_ms: 9_000, command: loopback_listener(tcp_port)}
      )

    assert {:ok, %{state: :owned, pid: os_pid}} = Server.ensure_available(pid)
    assert :ok = stop_supervised(Server)
    await_os_dead([os_pid])
  end

  @tag :tmp_dir
  test "stopping does not signal a pid that now belongs to someone else", %{tmp_dir: dir} do
    script_ps(dir)
    hold_ps(dir)
    tcp_port = free_port()
    command = {"bash", ["-c", background_child_command(dir)]}

    pid =
      start_supervised!(
        {Server, name: nil, port: tcp_port, start_timeout_ms: 9_000, command: command}
      )

    starting = Task.async(fn -> Server.ensure_available(pid) end)
    {root, _child} = await_background_child(dir)

    # Stands in for the server's own listener, once the launch is under way.
    {:ok, listener} = :gen_tcp.listen(tcp_port, [:binary, active: false, reuseaddr: true])
    on_exit(fn -> :gen_tcp.close(listener) end)
    assert {:ok, %{state: :owned, pid: ^root}} = Task.await(starting, 10_000)

    stranger = reuse_root_pid(dir)
    assert :ok = Server.stop(pid)
    assert os_alive?(stranger)
  end

  test "uses but refuses to stop an externally owned server" do
    tcp_port = free_port()
    {:ok, listener} = :gen_tcp.listen(tcp_port, [:binary, active: false, reuseaddr: true])
    on_exit(fn -> :gen_tcp.close(listener) end)

    pid = start_supervised!({Server, name: nil, port: tcp_port})

    assert {:ok, %{state: :external, pid: nil}} = Server.ensure_available(pid)
    assert {:error, :not_owned} = Server.stop(pid)
  end

  # A separate OS process that only holds a loopback port open, and gives up
  # after a minute should a failing test leave it behind.
  defp loopback_listener(tcp_port) do
    listen =
      "{ok, _} = gen_tcp:listen(#{tcp_port}, [{ip, {127,0,0,1}}]), receive after 60000 -> halt() end."

    {"erl", ["-noinput", "-boot", "no_dot_erlang", "-eval", listen]}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_address, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end
