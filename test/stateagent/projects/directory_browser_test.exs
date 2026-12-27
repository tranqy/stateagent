defmodule Stateagent.Projects.DirectoryBrowserTest do
  use ExUnit.Case, async: true

  alias Stateagent.Projects.DirectoryBrowser

  setup do
    base = Path.join(System.tmp_dir!(), "stateagent-browser-#{Ecto.UUID.generate()}")
    allowed = Path.join(base, "allowed")
    outside = Path.join(base, "allowed-elsewhere")
    File.mkdir_p!(Path.join(allowed, "Alpha/Nested"))
    File.mkdir_p!(Path.join(allowed, "beta"))
    File.mkdir_p!(outside)
    File.write!(Path.join(allowed, "notes.txt"), "secret file contents")
    {:ok, allowed} = Stateagent.Projects.canonical_directory(allowed)
    {:ok, outside} = Stateagent.Projects.canonical_directory(outside)
    on_exit(fn -> File.rm_rf!(base) end)
    %{allowed: allowed, outside: outside}
  end

  test "canonicalizes, deduplicates, labels, and deterministically lists injected roots", %{
    allowed: allowed
  } do
    roots = DirectoryBrowser.roots(roots: [{"Workspace", allowed}, {"Duplicate", allowed}])
    assert [%{id: "root-" <> _, label: "Workspace", path: ^allowed}] = roots

    assert {:ok, page} = DirectoryBrowser.browse(nil, roots: [{"Workspace", allowed}])
    assert page.path == allowed
    assert Enum.map(page.entries, & &1.name) == ["Alpha", "beta"]
    refute Enum.any?(page.entries, &(&1.name == "notes.txt"))
    assert [%{id: "breadcrumb-root", label: "Workspace", path: ^allowed}] = page.breadcrumbs
    assert page.parent == nil
  end

  test "supports breadcrumbs, parent navigation, and display-only filtering", %{allowed: allowed} do
    nested = Path.join(allowed, "Alpha/Nested")

    assert {:ok, page} =
             DirectoryBrowser.browse(nested, roots: [{"Workspace", allowed}], filter: " alp ")

    assert Enum.map(page.breadcrumbs, & &1.label) == ["Workspace", "Alpha", "Nested"]
    assert page.parent == Path.join(allowed, "Alpha")
    assert page.filter == "alp"
    assert page.entries == []

    assert {:ok, root_page} =
             DirectoryBrowser.browse(allowed,
               roots: [{"Workspace", allowed}],
               filter: "BE"
             )

    assert Enum.map(root_page.entries, & &1.name) == ["beta"]
  end

  test "rejects traversal, sibling-prefix, files, stale paths, and malformed input", %{
    allowed: allowed,
    outside: outside
  } do
    opts = [roots: [{"Workspace", allowed}]]

    assert {:error, %{code: :outside_roots}} =
             DirectoryBrowser.browse(Path.join(allowed, "../allowed-elsewhere"), opts)

    assert {:error, %{code: :outside_roots}} = DirectoryBrowser.browse(outside, opts)

    assert {:error, %{code: :not_directory}} =
             DirectoryBrowser.browse(Path.join(allowed, "notes.txt"), opts)

    assert {:error, %{code: :nonexistent}} =
             DirectoryBrowser.browse(Path.join(allowed, "gone"), opts)

    assert {:error, %{code: :malformed_path}} = DirectoryBrowser.browse("relative", opts)
    assert {:error, %{code: :malformed_path}} = DirectoryBrowser.browse(123, opts)
    assert {:error, %{code: :malformed_path}} = DirectoryBrowser.browse(allowed <> <<0>>, opts)
  end

  test "omits symlinks that escape or become stale and accepts canonical in-root links", %{
    allowed: allowed,
    outside: outside
  } do
    File.ln_s!(outside, Path.join(allowed, "escape"))
    File.ln_s!(Path.join(allowed, "Alpha"), Path.join(allowed, "inside-link"))
    File.ln_s!(Path.join(allowed, "missing"), Path.join(allowed, "broken"))

    assert {:ok, page} = DirectoryBrowser.browse(allowed, roots: [{"Workspace", allowed}])
    names = Enum.map(page.entries, & &1.name)

    refute "escape" in names
    refute "broken" in names
    assert "inside-link" in names

    assert Enum.find(page.entries, &(&1.name == "inside-link")).path ==
             Path.join(allowed, "Alpha")
  end

  test "uses the most-specific canonical root and reports empty root configuration", %{
    allowed: allowed
  } do
    nested = Path.join(allowed, "Alpha")

    assert {:ok, page} =
             DirectoryBrowser.browse(nested,
               roots: [{"Outer", allowed}, {"Inner", nested}]
             )

    assert page.root.label == "Inner"
    assert page.parent == nil
    assert {:error, %{code: :no_roots}} = DirectoryBrowser.browse(nil, roots: [])
    assert DirectoryBrowser.roots(roots: [{"Bad", "relative"}, :malformed]) == []
  end
end
