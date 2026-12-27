defmodule Stateagent.Workspaces.FilesTest do
  use ExUnit.Case, async: true

  alias Stateagent.Workspaces.Files

  setup do
    root = Path.join(System.tmp_dir!(), "stateagent-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "lib/nested"))
    File.write!(Path.join(root, "README.md"), "not inspected")
    File.write!(Path.join(root, "lib/alpha.ex"), "not inspected")
    File.write!(Path.join(root, "lib/nested/alphabet.ex"), "not inspected")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "returns relative regular files with deterministic ranking", %{root: root} do
    File.write!(Path.join(root, "lib/my_alpha_notes.txt"), "not inspected")

    assert {:ok, %{paths: paths, truncated?: false}} = Files.search(root, "alpha")

    assert paths == ["lib/alpha.ex", "lib/nested/alphabet.ex", "lib/my_alpha_notes.txt"]
    refute Enum.any?(paths, &(Path.type(&1) == :absolute))
  end

  test "zero and one character queries return bounded initial suggestions", %{root: root} do
    assert {:ok, %{paths: empty_query}} = Files.search(root, "")
    assert {:ok, %{paths: one_character}} = Files.search(root, "z")
    assert empty_query == one_character
    assert length(empty_query) <= 20
  end

  test "browse mode remains bounded and does not filter", %{root: root} do
    assert {:ok, %{paths: paths}} = Files.search(root, "missing", browse?: true)
    assert "README.md" in paths
    assert length(paths) <= 20
  end

  test "skips hidden, generated, symlinked, and special entries", %{root: root} do
    File.mkdir_p!(Path.join(root, ".hidden"))
    File.write!(Path.join(root, ".hidden/secret"), "not inspected")
    File.mkdir_p!(Path.join(root, "node_modules/pkg"))
    File.write!(Path.join(root, "node_modules/pkg/index.js"), "not inspected")

    outside =
      Path.join(System.tmp_dir!(), "stateagent-outside-#{System.unique_integer([:positive])}")

    File.write!(outside, "not inspected")
    File.ln_s!(outside, Path.join(root, "linked.txt"))
    File.ln_s!(Path.dirname(outside), Path.join(root, "linked-directory"))
    unreadable = Path.join(root, "unreadable.txt")
    File.write!(unreadable, "not inspected")
    File.chmod!(unreadable, 0o000)
    on_exit(fn -> File.rm(outside) end)

    assert {:ok, %{paths: paths}} = Files.search(root, "")
    refute Enum.any?(paths, &String.contains?(&1, "secret"))
    refute Enum.any?(paths, &String.contains?(&1, "node_modules"))
    refute "linked.txt" in paths
    refute Enum.any?(paths, &String.starts_with?(&1, "linked-directory/"))
    refute "unreadable.txt" in paths
  end

  test "rejects unsafe query carriers", %{root: root} do
    assert {:error, :invalid_query} = Files.search(root, "../secret")
    assert {:error, :invalid_query} = Files.search(root, "/etc")
    assert {:error, :invalid_query} = Files.search(root, "bad" <> <<0>>)
    assert {:error, :query_too_long} = Files.search(root, String.duplicate("x", 101))
  end

  test "sanitizes unavailable roots" do
    assert {:error, :unavailable} = Files.search("/definitely/not/a/stateagent/workspace", "")
  end

  test "caps traversal and marks the result truncated", %{root: root} do
    for index <- 1..10_010 do
      File.write!(Path.join(root, "file-#{index}"), "")
    end

    assert {:ok, %{paths: paths, examined: 10_000, truncated?: true}} = Files.search(root, "")
    assert length(paths) == 20
  end
end
