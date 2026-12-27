defmodule Stateagent.Test.CommandStub do
  @moduledoc false

  def run(spec, on_line) do
    test_pid = Process.get(:command_stub_test_pid)
    send(test_pid, {:command_invocation, spec})
    Enum.each(Process.get(:command_stub_lines, []), on_line)
    Process.get(:command_stub_result, {:ok, 0})
  end
end
