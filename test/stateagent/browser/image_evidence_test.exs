defmodule Stateagent.Browser.ImageEvidenceTest do
  use ExUnit.Case, async: true

  alias Stateagent.Browser.ImageEvidence

  test "derives PNG type and dimensions from signed bytes" do
    png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", 320::32, 200::32, 8, 6, 0, 0, 0, 0::32>>

    assert {:ok, "image/png", 320, 200} = ImageEvidence.inspect(png)
  end

  test "derives JPEG type and dimensions from a SOF segment" do
    jpeg = <<0xFF, 0xD8, 0xFF, 0xC0, 8::16, 8, 200::16, 320::16, 0>>
    assert {:ok, "image/jpeg", 320, 200} = ImageEvidence.inspect(jpeg)
  end

  test "rejects spoofed and truncated screenshot bodies" do
    assert {:error, "malformed_message"} = ImageEvidence.inspect("not a png")
    assert {:error, "malformed_message"} = ImageEvidence.inspect(<<137, 80, 78, 71>>)
  end
end
