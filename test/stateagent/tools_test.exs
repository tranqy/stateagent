defmodule Stateagent.ToolsTest do
  use ExUnit.Case, async: true

  import Stateagent.Test.OSHelpers

  alias Stateagent.Cancel
  alias Stateagent.Cancel.Handle
  alias Stateagent.Tools
  alias Stateagent.Workspaces.Workspace

  defp run(name, input, context \\ []) do
    workspace = %Workspace{
      session_id: "tools-test",
      kind: :temporary,
      path: System.tmp_dir!()
    }

    Tools.run(name, input, Keyword.put_new(context, :workspace, workspace))
  end

  describe "behaviour + registry" do
    test "every registered module implements Stateagent.Tool" do
      for module <- Tools.modules() do
        behaviours = module.module_info(:attributes) |> Keyword.get_values(:behaviour)
        assert Stateagent.Tool in List.flatten(behaviours)

        assert is_binary(module.name())
        assert is_binary(module.description())
        assert %{"type" => "object"} = module.parameters()
        assert is_boolean(module.requires_approval?())
      end
    end

    test "fetch/1 resolves wire names to modules" do
      assert {:ok, Stateagent.Tools.ReadFile} = Tools.fetch("read_file")
      assert {:ok, Stateagent.Tools.ListDir} = Tools.fetch("list_dir")
      assert {:ok, Stateagent.Tools.Bash} = Tools.fetch("bash")
      assert :error = Tools.fetch("frobnicate")
    end

    test "bash requires approval; read_file and list_dir do not" do
      assert Tools.requires_approval?("bash")
      refute Tools.requires_approval?("read_file")
      refute Tools.requires_approval?("list_dir")
    end

    test "unknown tools conservatively require approval" do
      assert Tools.requires_approval?("frobnicate")
    end

    test "running an unknown tool returns an error string" do
      assert {:error, "Unknown tool: frobnicate"} = run("frobnicate", %{})
    end
  end

  describe "definitions/0 and names/0" do
    test "exposes the native tools with input schemas" do
      assert Tools.names() ==
               ~w(read_file list_dir session_history checkpoint bash delegate delegation_decide delegation_status delegation_cancel delegation_result)

      for definition <- Tools.definitions() do
        assert %{"name" => _, "description" => _, "input_schema" => %{"type" => "object"}} =
                 definition
      end
    end
  end

  describe "read_file" do
    @tag :tmp_dir
    test "returns file contents", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "note.txt")
      File.write!(path, "hello world")

      assert {:ok, "hello world"} =
               run("read_file", %{"path" => "note.txt"}, workspace: workspace(tmp_dir))
    end

    @tag :tmp_dir
    test "resolves a relative path against the workspace", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "relative.txt"), "workspace read")

      assert {:ok, "workspace read"} =
               run("read_file", %{"path" => "relative.txt"}, workspace: workspace(tmp_dir))
    end

    @tag :tmp_dir
    test "resolves nested relative paths and keeps them contained", %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, "nested/deep"))
      File.write!(Path.join(tmp_dir, "nested/deep/file.txt"), "deep read")

      assert {:ok, "deep read"} =
               run("read_file", %{"path" => "nested/deep/file.txt"},
                 workspace: workspace(tmp_dir)
               )

      assert {:ok, "deep read"} =
               run("read_file", %{"path" => "nested/./deep/../deep/file.txt"},
                 workspace: workspace(tmp_dir)
               )
    end

    @tag :tmp_dir
    test "truncates huge files", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "big.txt")
      File.write!(path, String.duplicate("a", 60_000))

      assert {:ok, result} =
               run("read_file", %{"path" => "big.txt"}, workspace: workspace(tmp_dir))

      assert result =~ "[truncated: showing first 50000 of 60000 bytes]"
      assert byte_size(result) < 60_000
    end

    test "returns an error string for a missing file inside the workspace" do
      assert {:error, message} = run("read_file", %{"path" => "missing.txt"})
      assert message =~ "could not read"
      assert message =~ "missing.txt"
    end

    @tag :tmp_dir
    test "rejects absolute paths before any file access (sandbox boundary)", %{tmp_dir: tmp_dir} do
      secret = Path.join(Path.dirname(tmp_dir), "outside-secret.txt")
      File.write!(secret, "top secret")
      on_exit(fn -> File.rm!(secret) end)

      assert {:error, message} =
               run("read_file", %{"path" => secret}, workspace: workspace(tmp_dir))

      assert message =~ "must be relative to the workspace"
    end

    @tag :tmp_dir
    test "rejects .. escapes before any file access", %{tmp_dir: tmp_dir} do
      secret = Path.join(Path.dirname(tmp_dir), "outside-secret.txt")
      File.write!(secret, "top secret")
      on_exit(fn -> File.rm!(secret) end)

      for path <- ["../outside-secret.txt", "nested/../../outside-secret.txt", "~/.zshrc"] do
        assert {:error, message} =
                 run("read_file", %{"path" => path}, workspace: workspace(tmp_dir))

        assert message =~ "escapes the workspace sandbox"
      end
    end

    @tag :tmp_dir
    test "rejects symlinks in every component, wherever they point", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "root")
      File.mkdir_p!(Path.join(root, "real"))
      File.write!(Path.join(tmp_dir, "secret.txt"), "top secret")
      File.write!(Path.join(root, "real/inside.txt"), "inside")
      File.ln_s!(Path.join(tmp_dir, "secret.txt"), Path.join(root, "leaf"))
      File.ln_s!(tmp_dir, Path.join(root, "dir"))
      File.ln_s!("real", Path.join(root, "internal"))
      File.ln_s!("nowhere", Path.join(root, "dangling"))

      for path <- ["leaf", "dir/secret.txt", "internal/inside.txt", "dangling"] do
        assert {:error, message} = run("read_file", %{"path" => path}, workspace: workspace(root))
        assert message =~ "symlink"
      end

      assert {:ok, "inside"} =
               run("read_file", %{"path" => "real/inside.txt"}, workspace: workspace(root))
    end

    @tag :tmp_dir
    test "a workspace reached through a symlink still works", %{tmp_dir: tmp_dir} do
      File.mkdir!(Path.join(tmp_dir, "real"))
      File.write!(Path.join(tmp_dir, "real/a.txt"), "a")
      link = Path.join(tmp_dir, "link")
      File.ln_s!("real", link)

      assert {:ok, "a"} = run("read_file", %{"path" => "a.txt"}, workspace: workspace(link))
    end

    @tag :tmp_dir
    test "truncates on a character boundary", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "utf8.txt"), String.duplicate("a", 49_999) <> "éé")

      assert {:ok, result} =
               run("read_file", %{"path" => "utf8.txt"}, workspace: workspace(tmp_dir))

      assert String.valid?(result)
      assert result =~ "[truncated: showing first 49999 of 50003 bytes]"
    end

    @tag :tmp_dir
    test "refuses binary files, short or long", %{tmp_dir: tmp_dir} do
      for size <- [10, 60_000] do
        File.write!(Path.join(tmp_dir, "data.bin"), :binary.copy(<<0xFF>>, size))

        assert {:error, message} =
                 run("read_file", %{"path" => "data.bin"}, workspace: workspace(tmp_dir))

        assert message =~ "not UTF-8 text"
      end
    end

    test "does not load a huge file to return its start" do
      # Sparse: 1 TB on paper, nothing on disk. Reading it whole can't work.
      # In the system temp directory, because the checkout's volume may not
      # support sparse files.
      size = 1_000_000_000_000
      dir = Path.join(System.tmp_dir!(), "huge-file-#{System.unique_integer([:positive])}")
      File.mkdir!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      File.open!(Path.join(dir, "huge.txt"), [:write, :raw], fn file ->
        {:ok, _} = :file.position(file, size)
        :ok = :file.truncate(file)
      end)

      assert {:ok, result} = run("read_file", %{"path" => "huge.txt"}, workspace: workspace(dir))
      assert result =~ "showing first 50000 of #{size} bytes"
    end

    @tag :tmp_dir
    test "refuses anything but a regular file", %{tmp_dir: tmp_dir} do
      {_, 0} = System.cmd("mkfifo", [Path.join(tmp_dir, "pipe")])

      assert {:error, message} =
               run("read_file", %{"path" => "pipe"}, workspace: workspace(tmp_dir))

      assert message =~ "not a regular file"
      assert {:error, _} = run("read_file", %{"path" => "."}, workspace: workspace(tmp_dir))
    end

    test "rejects non-string paths instead of crashing" do
      assert {:error, message} = run("read_file", %{"path" => 42})
      assert message =~ "path must be a string"
    end
  end

  describe "list_dir" do
    @tag :tmp_dir
    test "lists sorted entries with a trailing slash on directories", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "b.txt"), "")
      File.mkdir!(Path.join(tmp_dir, "a_dir"))

      assert {:ok, "a_dir/\nb.txt"} =
               run("list_dir", %{"path" => "."}, workspace: workspace(tmp_dir))
    end

    @tag :tmp_dir
    test "reports an empty directory", %{tmp_dir: tmp_dir} do
      assert {:ok, "(empty directory)"} =
               run("list_dir", %{"path" => "."}, workspace: workspace(tmp_dir))
    end

    @tag :tmp_dir
    test "resolves a relative path against the workspace", %{tmp_dir: tmp_dir} do
      File.mkdir!(Path.join(tmp_dir, "nested"))
      File.write!(Path.join(tmp_dir, "nested/item.txt"), "")

      assert {:ok, "item.txt"} =
               run("list_dir", %{"path" => "nested"}, workspace: workspace(tmp_dir))
    end

    @tag :tmp_dir
    test "does not list through a symlink or reveal what one points at", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "root")
      File.mkdir!(root)
      File.ln_s!(tmp_dir, Path.join(root, "out"))

      assert {:ok, "out"} = run("list_dir", %{"path" => "."}, workspace: workspace(root))

      for path <- ["out", "out/root"] do
        assert {:error, message} = run("list_dir", %{"path" => path}, workspace: workspace(root))
        assert message =~ "symlink"
      end
    end

    test "returns an error string for a missing directory inside the workspace" do
      assert {:error, message} = run("list_dir", %{"path" => "nope"})
      assert message =~ "could not list"
      assert message =~ "nope"
    end

    @tag :tmp_dir
    test "rejects absolute paths and .. escapes (sandbox boundary)", %{tmp_dir: tmp_dir} do
      assert {:error, message} =
               run("list_dir", %{"path" => "/etc"}, workspace: workspace(tmp_dir))

      assert message =~ "must be relative to the workspace"

      assert {:error, message} =
               run("list_dir", %{"path" => "../.."}, workspace: workspace(tmp_dir))

      assert message =~ "escapes the workspace sandbox"
    end
  end

  describe "bash" do
    test "returns exit code plus combined stdout and stderr" do
      assert {:ok, result} =
               run("bash", %{"command" => "echo out; echo err >&2; exit 3"})

      assert result =~ "exit code: 3"
      assert result =~ "out"
      assert result =~ "err"
    end

    @tag :tmp_dir
    test "runs with the workspace as cwd", %{tmp_dir: tmp_dir} do
      assert {:ok, result} =
               run("bash", %{"command" => "pwd"}, workspace: workspace(tmp_dir))

      assert result =~ tmp_dir
    end

    test "returns a normalized error when the workspace cannot be used as cwd" do
      missing = Path.join(System.tmp_dir!(), "missing-workspace-#{Ecto.UUID.generate()}")

      assert {:error, message} =
               run("bash", %{"command" => "pwd"}, workspace: workspace(missing))

      assert message =~ "could not start bash in #{missing}"
    end

    test "times out long-running commands" do
      assert {:error, message} =
               run("bash", %{"command" => "sleep 5"}, timeout: 100)

      assert message =~ "timed out after 100ms"
    end

    test "times out a command that never stops writing" do
      task = Task.async(fn -> run("bash", %{"command" => "yes"}, timeout: 200) end)

      assert {:ok, {:error, message}} = Task.yield(task, 10_000) || Task.shutdown(task)
      assert message =~ "timed out after 200ms"
    end

    test "keeps only the start of long output" do
      assert {:ok, result} =
               run("bash", %{"command" => "head -c 300000 /dev/zero | tr '\\0' a"})

      assert result =~ "exit code: 0"
      assert result =~ "[truncated: showing first 100000 of 300000 bytes]"
      assert byte_size(result) < 101_000
    end

    @tag :tmp_dir
    test "timeout kills the whole OS process tree, not just the task", %{tmp_dir: tmp_dir} do
      pid_file = Path.join(tmp_dir, "child.pid")
      command = "sleep 500 & echo $! > \"#{pid_file}\"; wait"

      task =
        Task.async(fn ->
          run("bash", %{"command" => command}, timeout: 500, cancel_grace_ms: 1_000)
        end)

      # The tree is provably live before the timeout fires, so the kill
      # below is exercised against a real child regardless of spawn latency.
      child_pid = await_pid_file(pid_file)

      assert {:error, message} = Task.await(task, 5_000)
      assert message =~ "timed out after 500ms"
      await_os_dead([child_pid])
    end

    @tag :tmp_dir
    test "a running command registers a cancel handle; stop_session kills its tree", %{
      tmp_dir: tmp_dir
    } do
      session_id = "sess-bash-handle-#{System.unique_integer([:positive])}"
      pid_file = Path.join(tmp_dir, "child.pid")
      command = "sleep 500 & echo $! > \"#{pid_file}\"; wait"

      task =
        Task.async(fn ->
          run("bash", %{"command" => command},
            session_id: session_id,
            timeout: 10_000,
            cancel_grace_ms: 1_000
          )
        end)

      child_pid = await_pid_file(pid_file)

      # The tool registers its handle just after the spawn, so the shell can
      # write the pid file first; wait for the registration, not the file.
      assert [%Handle{label: "bash: " <> _}] = await_handles(session_id)

      # The graceful-cancel hook: SIGTERM the tree, bounded reap, done.
      tokens = Cancel.stop_session(session_id)
      assert :ok = Cancel.reap(tokens, 2_000)
      await_os_dead([child_pid])

      # The shell died by signal, so the tool returns its exit status
      # (143 = 128 + SIGTERM) — not a timeout — and unregisters on the way out.
      assert {:ok, result} = Task.await(task, 5_000)
      assert result =~ "exit code: 143"
      assert Cancel.lookup(session_id) == []
    end

    @tag :tmp_dir
    test "a timeout says so when background processes may still be running", %{tmp_dir: dir} do
      script_ps(dir)
      hold_ps(dir)
      command = background_child_command(dir)
      task = Task.async(fn -> run("bash", %{"command" => command}, timeout: 1_500) end)

      {root, child} = await_background_child(dir)
      exit_root(dir, root)
      put_processes(dir, [{child, 1, 2, "sleep 40"}])

      assert {:error, message} = Task.await(task, 10_000)
      assert message =~ "timed out after 1500ms"
      assert message =~ "may still be running"
      assert os_alive?(child)
    end

    @tag :tmp_dir
    test "a timeout that stopped every process does not warn about any", %{tmp_dir: dir} do
      script_ps(dir)
      hold_ps(dir)
      command = background_child_command(dir)
      task = Task.async(fn -> run("bash", %{"command" => command}, timeout: 300) end)
      {root, child} = await_background_child(dir)

      assert {:error, message} = Task.await(task, 10_000)
      refute message =~ "may still be running"
      await_os_dead([root, child])
    end

    @tag :tmp_dir
    test "cancelling does not signal a pid that now belongs to someone else", %{tmp_dir: dir} do
      session_id = "sess-bash-reused-#{System.unique_integer([:positive])}"
      script_ps(dir)
      hold_ps(dir)
      command = background_child_command(dir)

      task =
        Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
          run("bash", %{"command" => command}, session_id: session_id, timeout: 20_000)
        end)

      # Registered at once, and again when the start time is known.
      provisional = await_handles(session_id)
      await_background_child(dir)

      await("the identified handle", fn ->
        Cancel.lookup(session_id) not in [[], provisional]
      end)

      stranger = reuse_root_pid(dir)

      assert [_] = tokens = Cancel.stop_session(session_id)
      Task.shutdown(task, :brutal_kill)
      Cancel.reap(tokens, 100)

      assert os_alive?(stranger)
    end

    @tag :tmp_dir
    test "a command cancelled before its start time is known is still stopped", %{tmp_dir: dir} do
      session_id = "sess-bash-early-#{System.unique_integer([:positive])}"
      script_ps(dir)
      hold_ps(dir)
      command = background_child_command(dir)

      task =
        Task.Supervisor.async_nolink(Stateagent.ToolTaskSupervisor, fn ->
          run("bash", %{"command" => command}, session_id: session_id, timeout: 20_000)
        end)

      await_handles(session_id)
      stopping = Task.async(fn -> Cancel.stop_session(session_id) end)
      {root, child} = await_background_child(dir)

      assert [_] = tokens = Task.await(stopping, 10_000)
      Task.shutdown(task, :brutal_kill)
      Cancel.reap(tokens, 1_000)
      await_os_dead([root, child])
    end

    test "runs fine without a session_id in the context and registers nothing" do
      session_id = "sess-bash-none-#{System.unique_integer([:positive])}"

      assert {:ok, result} = run("bash", %{"command" => "echo hi"}, timeout: 10_000)
      assert result =~ "exit code: 0"
      assert result =~ "hi"
      assert Cancel.lookup(session_id) == []
    end
  end

  test "invalid input returns an error string instead of crashing" do
    assert {:error, message} = run("read_file", %{"wrong" => "key"})
    assert message =~ "invalid input"
  end

  defp workspace(path) do
    %Workspace{session_id: "tools-test", kind: :temporary, path: path}
  end

  defp await_handles(session_id, attempts \\ 1000) do
    case Cancel.lookup(session_id) do
      [] ->
        assert attempts > 0, "no cancel handle registered for #{session_id}"

        receive do
        after
          5 -> :ok
        end

        await_handles(session_id, attempts - 1)

      handles ->
        handles
    end
  end
end
