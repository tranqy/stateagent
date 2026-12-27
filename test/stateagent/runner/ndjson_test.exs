defmodule Stateagent.Runner.NDJSONTest do
  use ExUnit.Case, async: true

  alias Stateagent.Runner.NDJSON

  test "decodes an object while preserving the byte-for-byte raw line" do
    raw = ~s({"type":"result","result":"done"}  \n)

    assert {:json, %{"type" => "result", "result" => "done"}, ^raw} =
             NDJSON.decode_line(raw)
  end

  test "classifies malformed and non-object JSON without discarding raw input" do
    malformed = "not-json\n"
    scalar = "42\n"

    assert {:invalid, %Jason.DecodeError{}, ^malformed} = NDJSON.decode_line(malformed)
    assert {:invalid, %Jason.DecodeError{}, ^scalar} = NDJSON.decode_line(scalar)
  end

  test "classifies whitespace-only lines and preserves them" do
    raw = "  \n"
    assert {:blank, ^raw} = NDJSON.decode_line(raw)
  end
end
