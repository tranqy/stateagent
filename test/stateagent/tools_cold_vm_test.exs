defmodule Stateagent.ToolsColdVMTest do
  use ExUnit.Case, async: true

  test "definitions are complete and identical before and after modules load" do
    # A separate VM keeps this independent of test order without unloading
    # modules that concurrent sessions may be using in the test VM.
    script = """
    import ExUnit.Assertions
    alias Stateagent.Tools

    assert Enum.all?(Tools.modules(), &(:code.is_loaded(&1) == false))
    cold = Tools.definitions()
    Enum.each(Tools.modules(), &Code.ensure_loaded!/1)
    warm = Tools.definitions()

    assert cold == warm
    assert Enum.map(cold, & &1["name"]) ==
      ~w(read_file list_dir session_history checkpoint bash delegate delegation_decide delegation_status delegation_cancel delegation_result)
    assert Tools.names() == Enum.map(cold, & &1["name"])
    for definition <- cold do
      assert {:ok, _} = Tools.fetch(definition["name"])
      assert %{"description" => _, "input_schema" => %{"type" => "object"}} = definition
    end
    """

    assert_in_fresh_vm(script)
  end

  test "configured extra tools are advertised from the first call" do
    assert_in_fresh_vm("""
    import ExUnit.Assertions
    alias Stateagent.Tools
    extra = Stateagent.Agent.LoopTest.ContextProbeTool
    Application.put_env(:stateagent, :extra_tools, [extra])
    assert :code.is_loaded(extra) == false

    cold = Tools.definitions()
    assert List.last(cold)["name"] == "context_probe"
    assert cold == Tools.definitions()
    assert Tools.names() == Enum.map(cold, & &1["name"])
    assert {:ok, ^extra} = Tools.fetch("context_probe")
    """)
  end

  test "an unloadable configured tool fails explicitly" do
    assert_in_fresh_vm("""
    import ExUnit.Assertions
    Application.put_env(:stateagent, :extra_tools, [Stateagent.MissingTool])
    assert_raise ArgumentError, fn -> Stateagent.Tools.definitions() end
    """)
  end

  defp assert_in_fresh_vm(script) do
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ ["-e", script],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end
end
