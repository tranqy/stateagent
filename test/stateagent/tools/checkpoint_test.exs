defmodule Stateagent.Tools.CheckpointTest do
  use ExUnit.Case, async: true

  alias Stateagent.Tools
  alias Stateagent.Tools.Checkpoint

  test "is registered, needs no approval and acknowledges" do
    assert {:ok, Checkpoint} = Tools.fetch("checkpoint")
    refute Tools.requires_approval?("checkpoint")
    assert {:ok, "Checkpoint noted."} = Tools.run("checkpoint", %{})

    assert {:ok, "Checkpoint noted: Wrote the parser"} =
             Tools.run("checkpoint", %{"completed" => "  Wrote the parser\n"})
  end

  test "definitions and names can leave it out" do
    assert "checkpoint" in Tools.names()
    refute "checkpoint" in Tools.names(["checkpoint"])
    refute Enum.any?(Tools.definitions(["checkpoint"]), &(&1["name"] == "checkpoint"))
    assert length(Tools.definitions(["checkpoint"])) == length(Tools.definitions()) - 1
  end

  test "never fails on odd input" do
    assert {:ok, "Checkpoint noted."} = Tools.run("checkpoint", %{"completed" => 42})
    assert {:ok, "Checkpoint noted."} = Tools.run("checkpoint", %{"completed" => "   "})
  end

  test "caps the note at 500 bytes without splitting a character" do
    note = Checkpoint.note(%{"completed" => String.duplicate("é", 400)})
    assert String.valid?(note)
    assert String.ends_with?(note, "…")
    assert byte_size(note) <= 500 + byte_size("…")
    assert Checkpoint.note(%{}) == nil
  end
end
