defmodule StateagentWeb.Observatory.SourceLiveTest do
  use StateagentWeb.ConnCase, async: true

  setup :log_in_operator

  import Phoenix.LiveViewTest

  alias StateagentWeb.Observatory.SourceFiles

  describe "viewer" do
    test "serves a whitelisted lib/ file with per-line anchors", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/observatory/source/lib/stateagent/agent/loop.ex")

      assert has_element?(view, "#source-path", "lib/stateagent/agent/loop.ex")
      assert html =~ "defmodule Stateagent.Agent.Loop"

      # Line rows carry L<n> ids and self-anchor links, so guide links can
      # deep-link a line with #L<n>.
      assert has_element?(view, "#source #L1 a[href='#L1']")
      assert has_element?(view, "#source #L42 a[href='#L42']")
    end

    test "serves .heex templates under lib/", %{conn: conn} do
      {:ok, _view, html} =
        live(conn, ~p"/observatory/source/lib/stateagent_web/components/layouts/root.html.heex")

      assert html =~ "html"
    end
  end

  describe "rejection (redirects to the guide, never 500)" do
    test "traversal out of lib/ via ..", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/observatory/guide"}}} =
               live(conn, "/observatory/source/lib/../config/dev.exs")
    end

    test "paths outside lib/", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/observatory/guide"}}} =
               live(conn, "/observatory/source/config/runtime.exs")

      assert {:error, {:live_redirect, %{to: "/observatory/guide"}}} =
               live(conn, "/observatory/source/mix.exs")
    end

    test "non-whitelisted extensions and directories", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/observatory/guide"}}} =
               live(conn, "/observatory/source/lib/stateagent")
    end

    test "files that do not exist", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/observatory/guide"}}} =
               live(conn, "/observatory/source/lib/nope/missing.ex")
    end
  end

  describe "SourceFiles.fetch/1" do
    test "resolves ..-laden paths before whitelisting" do
      assert {:error, :forbidden} = SourceFiles.fetch("lib/../mix.exs")
      assert {:error, :forbidden} = SourceFiles.fetch("lib/stateagent/../../config/dev.exs")
    end

    test "rejects absolute paths outside the project" do
      assert {:error, :forbidden} = SourceFiles.fetch("/etc/passwd")
    end

    test "rejects empty input" do
      assert {:error, :not_found} = SourceFiles.fetch([])
      assert {:error, :not_found} = SourceFiles.fetch("")
    end

    @tag :tmp_dir
    test "rejects symlinks anywhere in the path (no escaping lib/ via links)", %{tmp_dir: root} do
      # A fake project root: lib/real.ex is a plain file, lib/link.ex is a
      # symlink to a secret outside lib/, and lib/linkdir is a symlinked dir.
      File.mkdir_p!(Path.join(root, "lib"))
      File.mkdir_p!(Path.join(root, "secret"))
      File.write!(Path.join(root, "lib/real.ex"), "defmodule Real do\nend")
      File.write!(Path.join(root, "secret/hidden.ex"), "defmodule Hidden do\nend")
      File.ln_s!(Path.join(root, "secret/hidden.ex"), Path.join(root, "lib/link.ex"))
      File.ln_s!(Path.join(root, "secret"), Path.join(root, "lib/linkdir"))

      assert {:ok, %{path: "lib/real.ex"}} = SourceFiles.fetch("lib/real.ex", root: root)
      assert {:error, :not_found} = SourceFiles.fetch("lib/link.ex", root: root)
      assert {:error, :not_found} = SourceFiles.fetch("lib/linkdir/hidden.ex", root: root)
    end

    @tag :tmp_dir
    test "rejects files over the size cap", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "lib"))

      File.write!(
        Path.join(root, "lib/big.ex"),
        String.duplicate("x", SourceFiles.max_bytes() + 1)
      )

      assert {:error, :too_large} = SourceFiles.fetch("lib/big.ex", root: root)
    end

    test "returns the relative path and the file's lines" do
      assert {:ok, %{path: "lib/stateagent/events.ex", lines: lines}} =
               SourceFiles.fetch(["lib", "stateagent", "events.ex"])

      assert Enum.at(lines, 0) == "defmodule Stateagent.Events do"
    end
  end
end
