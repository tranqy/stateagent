defmodule Stateagent.ServerScriptTest do
  use ExUnit.Case, async: true

  @source Path.expand("../../scripts/server", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "stateagent-server-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {root, 0} = System.cmd("pwd", ["-P"], cd: root)
    root = String.trim(root)
    bin = Path.join(root, "fake-bin")
    state = Path.join(root, "fake-state")
    File.mkdir_p!(Path.join(root, "scripts"))
    File.mkdir_p!(bin)
    File.mkdir_p!(state)
    File.cp!(@source, Path.join(root, "scripts/server"))

    write_fake(bin, "git", ~S'''
    case "$*" in
      *"rev-parse --show-toplevel"*) printf '%s\n' "$FAKE_GIT_ROOT" ;;
      *"hash-object --stdin"*) cat >/dev/null; printf '%s\n' "$FAKE_GIT_HASH" ;;
      *) echo "unexpected git: $*" >&2; exit 90 ;;
    esac
    ''')

    write_fake(bin, "lsof", ~S'''
    printf 'lsof %s\n' "$*" >> "$FAKE_STATE/calls"
    port=""
    for arg in "$@"; do case "$arg" in -iTCP:*) port="${arg#-iTCP:}" ;; esac; done
    case ",${OCCUPIED_PORTS:-}," in *",${port},"*) echo 999; exit 0 ;; *) exit 1 ;; esac
    ''')

    write_fake(bin, "curl", ~S'''
    printf 'curl %s\n' "$*" >> "$FAKE_STATE/calls"
    printf 'curl-config %s\n' "$(cat)" >> "$FAKE_STATE/calls"
    printf '%s' "${HTTP_STATUS:-000}"
    [[ "${HTTP_STATUS:-000}" == 000 ]] && exit 7
    ''')

    write_fake(bin, "sleep", ~S'''
    printf 'sleep %s\n' "$*" >> "$FAKE_STATE/calls"
    [[ "${REAL_SLEEP:-false}" == true ]] && exec /bin/sleep "$@"
    exit 0
    ''')

    write_fake(bin, "tmux", ~S'''
    printf 'tmux %s\n' "$*" >> "$FAKE_STATE/calls"
    cmd="$1"; shift
    case "$cmd" in
      has-session) [[ -f "$FAKE_STATE/session" ]] ;;
      show-options)
        option="${@: -1}"
        [[ -f "$FAKE_STATE/option-${option}" ]] || exit 1
        cat "$FAKE_STATE/option-${option}"
        ;;
      new-session)
        touch "$FAKE_STATE/session"
        printf '%s\n' "$*" > "$FAKE_STATE/launch"
        ;;
      set-option)
        option="${@: -2:1}"; value="${@: -1}"
        printf '%s' "$value" > "$FAKE_STATE/option-${option}"
        ;;
      display-message) echo 4242 ;;
      list-panes)
        [[ -f "$FAKE_STATE/session" ]] || exit 1
        cat "$FAKE_STATE/panes" 2>/dev/null || true
        ;;
      kill-session)
        [[ "${TMUX_KILL_FAIL:-false}" == true ]] && exit 5
        rm -f "$FAKE_STATE/session"
        ;;
      capture-pane) echo fake-pane ;;
      attach-session) echo fake-attach ;;
      *) echo "unexpected tmux: $cmd $*" >&2; exit 91 ;;
    esac
    ''')

    env = [
      {"PATH", bin <> ":/bin:/usr/bin"},
      {"FAKE_GIT_ROOT", root},
      {"FAKE_GIT_HASH", "0000002aabcd9999999999999999999999999999"},
      {"FAKE_STATE", state},
      {"OCCUPIED_PORTS", ""},
      {"HTTP_STATUS", "000"},
      {"OBSERVATORY_TOKEN", nil},
      {"OBSERVATORY_USERNAME", nil},
      {"OBSERVATORY_PASSWORD", nil}
    ]

    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, state: state, env: env, script: Path.join(root, "scripts/server")}
  end

  test "config uses physical root identity and is read-only", ctx do
    alias_root = ctx.root <> "-alias"
    File.ln_s!(ctx.root, alias_root)

    result =
      run(Path.join(alias_root, "scripts/server"), "config", ctx.env, cd: System.tmp_dir!())

    assert result.status == 0
    assert result.output =~ "canonical_root=#{ctx.root}"
    assert result.output =~ "root_token=0000002aabcd"
    assert result.output =~ "session=stateagent-phx-0000002aabcd"
    assert result.output =~ "port=4193"
    assert result.output =~ "port_provenance=automatic"
    assert result.output =~ "server_url=http://127.0.0.1:4193"
    refute File.exists?(Path.join(ctx.state, "session"))
    refute calls(ctx) =~ "tmux new-session"
  end

  test "distinct roots receive distinct identities and deterministic starts", ctx do
    other = duplicate_root(ctx, "abcdef01999999999999999999999999999999")
    one = run(ctx.script, "config", ctx.env)
    two = run(other.script, "config", other.env)

    assert one.output =~ "session=stateagent-phx-0000002aabcd"
    assert one.output =~ "port=4193"
    assert two.output =~ "session=stateagent-phx-abcdef019999"
    assert two.output =~ "port=4157"
  end

  test "automatic probing skips occupied ports cyclically and exhausts after 100", ctx do
    result = run(ctx.script, "config", put_env(ctx.env, "OCCUPIED_PORTS", "4193,4194"))
    assert result.status == 0
    assert result.output =~ "port=4195"

    wrapped =
      run(
        ctx.script,
        "config",
        put_env(ctx.env, "OCCUPIED_PORTS", Enum.map_join(4193..4199, ",", &to_string/1))
      )

    assert wrapped.output =~ "port=4100"

    all = Enum.map_join(4100..4199, ",", &to_string/1)
    exhausted = run(ctx.script, "config", put_env(ctx.env, "OCCUPIED_PORTS", all))
    assert exhausted.status == 1
    assert exhausted.output =~ "No available development server port"

    assert calls(ctx)
           |> String.split("\n", trim: true)
           |> Enum.count(&String.starts_with?(&1, "lsof ")) == 113
  end

  test "explicit occupied PORT refuses without fallback", ctx do
    env = ctx.env |> put_env("PORT", "4555") |> put_env("OCCUPIED_PORTS", "4555")
    result = run(ctx.script, "start", env)
    assert result.status == 1
    assert result.output =~ "port 4555 already has an external listener"
    refute calls(ctx) =~ "-iTCP:410"
    refute calls(ctx) =~ "tmux new-session"
  end

  test "invalid overrides are usage errors", ctx do
    for {key, value} <- [
          {"PORT", "0"},
          {"PORT", "abc"},
          {"STATEAGENT_SERVER_SESSION", "bad name"},
          {"STATEAGENT_SERVER_URL", "ftp://example.test"},
          {"STATEAGENT_SERVER_URL", "http://bad url"}
        ] do
      result = run(ctx.script, "config", put_env(ctx.env, key, value))
      assert result.status == 2, "expected #{key}=#{inspect(value)} to exit 2: #{result.output}"
    end
  end

  test "overrides affect only their documented dimensions", ctx do
    env =
      ctx.env
      |> put_env("PORT", "4555")
      |> put_env("STATEAGENT_SERVER_SESSION", "custom.session")
      |> put_env("STATEAGENT_SERVER_URL", "https://health.example.test/base/")

    result = run(ctx.script, "config", env)
    assert result.status == 0
    assert result.output =~ "session=custom.session"
    assert result.output =~ "port=4555"
    assert result.output =~ "server_url=https://health.example.test/base"
    assert result.output =~ "session_override=true"
    assert result.output =~ "url_override=true"
  end

  test "start exports PORT and records every ownership marker", ctx do
    result = run(ctx.script, "start", put_env(ctx.env, "HTTP_STATUS", "200"))
    assert result.status == 0
    assert File.read!(Path.join(ctx.state, "launch")) =~ "export PORT=4193; exec mix phx.server"
    assert option(ctx, "@stateagent-root") == ctx.root
    assert option(ctx, "@stateagent-token") == "0000002aabcd"
    assert option(ctx, "@stateagent-port") == "4193"
    assert option(ctx, "@stateagent-pid") == "4242"
    assert option(ctx, "@stateagent-owner-version") == "1"
  end

  test "unmarked and mismatched sessions fail closed for every control", ctx do
    File.touch!(Path.join(ctx.state, "session"))

    for command <- ~w(start stop restart logs attach) do
      File.write!(Path.join(ctx.state, "calls"), "")
      result = run(ctx.script, command, ctx.env)
      assert result.status == 1
      assert result.output =~ "ownership markers"
      refute calls(ctx) =~ "kill-session"
      refute calls(ctx) =~ "new-session"
      refute calls(ctx) =~ "capture-pane"
      refute calls(ctx) =~ "attach-session"
    end

    mark_owned(ctx, root: "/another/root", token: "ffffffffffff", port: "4193")
    result = run(ctx.script, "stop", ctx.env)
    assert result.status == 1
    assert result.output =~ "another checkout"
    refute calls(ctx) =~ "kill-session"
  end

  test "owned controls and successful restart target only the marked session", ctx do
    File.touch!(Path.join(ctx.state, "session"))
    mark_owned(ctx, root: ctx.root, token: "0000002aabcd", port: "4193")
    assert run(ctx.script, "logs", ctx.env).output =~ "fake-pane"
    assert run(ctx.script, "attach", ctx.env).output =~ "fake-attach"

    env =
      ctx.env
      |> put_env("HTTP_STATUS", "200")
      |> put_env("OCCUPIED_PORTS", "4193")

    assert run(ctx.script, "restart", env).status == 0
    assert calls(ctx) =~ "tmux kill-session -t stateagent-phx-0000002aabcd"
    assert calls(ctx) =~ "tmux new-session -d -s stateagent-phx-0000002aabcd"
    assert File.read!(Path.join(ctx.state, "launch")) =~ "export PORT=4194; exec mix phx.server"
    assert option(ctx, "@stateagent-port") == "4194"

    assert calls(ctx) =~
             "curl --silent --max-time 2 --output /dev/null --write-out %{http_code} --config - http://127.0.0.1:4194/observatory"
  end

  test "health check and start output authenticate with the Observatory token file", ctx do
    File.write!(Path.join(ctx.root, "stateagent_dev.observatory_token"), "file-token\n")

    result = run(ctx.script, "start", put_env(ctx.env, "HTTP_STATUS", "200"))

    assert result.status == 0
    assert result.output =~ "Observatory: http://127.0.0.1:4193/observatory?token=file-token"
    assert calls(ctx) =~ ~s(curl-config header = "Authorization: Bearer file-token")
    refute calls(ctx) =~ ~r/^curl .*file-token/m
  end

  test "a server URL override receives the credential and the login link", ctx do
    env =
      ctx.env
      |> put_env("HTTP_STATUS", "200")
      |> put_env("OBSERVATORY_TOKEN", "env-token")
      |> put_env("STATEAGENT_SERVER_URL", "https://observatory.example.test/base/")

    result = run(ctx.script, "start", env)

    assert result.status == 0

    assert result.output =~
             "Observatory: https://observatory.example.test/base/observatory?token=env-token"

    assert calls(ctx) =~ ~r{^curl .* https://observatory\.example\.test/base/observatory$}m
    assert calls(ctx) =~ ~s(curl-config header = "Authorization: Bearer env-token")
  end

  test "OBSERVATORY_TOKEN overrides the token file", ctx do
    File.write!(Path.join(ctx.root, "stateagent_dev.observatory_token"), "file-token\n")

    env = ctx.env |> put_env("HTTP_STATUS", "200") |> put_env("OBSERVATORY_TOKEN", "env-token")
    result = run(ctx.script, "start", env)

    assert result.output =~ "observatory?token=env-token"
    assert calls(ctx) =~ "Bearer env-token"
  end

  test "health check uses Basic credentials when configured", ctx do
    env =
      ctx.env
      |> put_env("HTTP_STATUS", "200")
      |> put_env("OBSERVATORY_USERNAME", "op")
      |> put_env("OBSERVATORY_PASSWORD", "pw")

    result = run(ctx.script, "start", env)

    assert result.status == 0
    assert result.output =~ "(HTTP Basic auth)"
    refute result.output =~ "token="
    assert calls(ctx) =~ ~s(curl-config user = "op:pw")
  end

  test "stop shuts the server down in an orderly way before the session goes", ctx do
    vm =
      start_vm(
        ctx,
        "trap 'echo orderly > \"$FAKE_STATE/shutdown\"; rm \"$FAKE_STATE/session\"; exit 0' TERM"
      )

    result = run(ctx.script, "stop", put_env(ctx.env, "REAL_SLEEP", "true"))

    assert result.status == 0
    assert result.output =~ "Stateagent stopped"
    refute result.output =~ "left running"
    assert_receive {^vm, {:exit_status, 0}}, 5_000
    assert File.read!(Path.join(ctx.state, "shutdown")) == "orderly\n"
    refute calls(ctx) =~ "tmux kill-session"
  end

  test "stop kills the session and says so when the server ignores the request", ctx do
    start_vm(ctx, "trap '' TERM")

    result = run(ctx.script, "stop", ctx.env)

    assert result.status == 0
    assert result.output =~ "did not shut down in time"
    assert result.output =~ "may be left running"
    assert calls(ctx) =~ "tmux kill-session"
  end

  test "stop signals only a live process of the owned session", ctx do
    vm = start_vm(ctx, "trap 'exit 3' TERM")
    pid = option(ctx, "@stateagent-pid")

    # The recorded pid is dead in tmux's view, belongs to no pane, or is not a pid.
    for {recorded, panes} <- [
          {pid, "dead #{pid}"},
          {pid, "live 1#{pid}"},
          {"-#{pid}", "live -#{pid}"}
        ] do
      File.touch!(Path.join(ctx.state, "session"))
      File.write!(Path.join(ctx.state, "option-@stateagent-pid"), recorded)
      File.write!(Path.join(ctx.state, "panes"), panes <> "\n")

      result = run(ctx.script, "stop", ctx.env)
      assert result.status == 0
      assert result.output =~ "could not be asked to shut down"
      assert calls(ctx) =~ "tmux kill-session"
    end

    refute_receive {^vm, {:exit_status, _}}, 200
  end

  test "restart stops when killing the owned session fails", ctx do
    File.touch!(Path.join(ctx.state, "session"))
    mark_owned(ctx, root: ctx.root, token: "0000002aabcd", port: "4193")

    result = run(ctx.script, "restart", put_env(ctx.env, "TMUX_KILL_FAIL", "true"))
    assert result.status == 1
    assert result.output =~ "Failed to stop owned tmux session"
    refute calls(ctx) =~ "tmux new-session"
  end

  test "control-only commands do not probe ports before ownership checks", ctx do
    all = Enum.map_join(4100..4199, ",", &to_string/1)
    env = put_env(ctx.env, "OCCUPIED_PORTS", all)

    assert run(ctx.script, "stop", env).output =~ "is not running"
    refute calls(ctx) =~ "lsof "

    File.touch!(Path.join(ctx.state, "session"))
    mark_owned(ctx, root: ctx.root, token: "0000002aabcd", port: "corrupt")
    assert run(ctx.script, "stop", env).status == 0
    assert calls(ctx) =~ "tmux kill-session"
    refute calls(ctx) =~ "lsof "
  end

  test "status distinguishes all ownership and listener states", ctx do
    assert %{status: 1, output: stopped} = run(ctx.script, "status", ctx.env)
    assert stopped =~ "stopped"

    external_env = ctx.env |> put_env("PORT", "4555") |> put_env("OCCUPIED_PORTS", "4555")
    assert %{status: 1, output: external} = run(ctx.script, "status", external_env)
    assert external =~ "external-listener"

    File.touch!(Path.join(ctx.state, "session"))
    assert run(ctx.script, "status", ctx.env).output =~ "unowned-legacy"
    mark_owned(ctx, root: "/wrong", token: "ffffffffffff", port: "4193")
    assert run(ctx.script, "status", ctx.env).output =~ "ownership-mismatch"
    mark_owned(ctx, root: ctx.root, token: "0000002aabcd", port: "4193")

    assert run(ctx.script, "status", put_env(ctx.env, "HTTP_STATUS", "503")).output =~
             "owned-unhealthy"

    assert %{status: 0, output: healthy} =
             run(ctx.script, "status", put_env(ctx.env, "HTTP_STATUS", "200"))

    assert healthy =~ "owned-running/healthy"
  end

  test "HTTP health never establishes ownership or frees an occupied listener", ctx do
    env =
      ctx.env
      |> put_env("PORT", "4555")
      |> put_env("OCCUPIED_PORTS", "4555")
      |> put_env("HTTP_STATUS", "200")

    result = run(ctx.script, "start", env)
    assert result.status == 1
    assert result.output =~ "external listener"
    refute calls(ctx) =~ "tmux new-session"
    refute calls(ctx) =~ "tmux kill-session"
    refute calls(ctx) =~ "curl "
  end

  test "an explicit port cannot make a different owned listener appear healthy", ctx do
    File.touch!(Path.join(ctx.state, "session"))
    mark_owned(ctx, root: ctx.root, token: "0000002aabcd", port: "4193")

    env = ctx.env |> put_env("PORT", "4555") |> put_env("HTTP_STATUS", "200")
    assert run(ctx.script, "start", env).output =~ "marked for a different port"
    assert run(ctx.script, "status", env).output =~ "owned-unhealthy"
    refute calls(ctx) =~ "curl "
  end

  defp run(script, command, env, opts \\ []) do
    {output, status} =
      System.cmd("bash", [script, command],
        env: env,
        cd: Keyword.get(opts, :cd, Path.dirname(script)),
        stderr_to_stdout: true
      )

    %{output: output, status: status}
  end

  defp put_env(env, key, value), do: List.keystore(env, key, 0, {key, value})

  defp calls(ctx) do
    case File.read(Path.join(ctx.state, "calls")) do
      {:ok, text} -> text
      _ -> ""
    end
  end

  defp option(ctx, name), do: File.read!(Path.join(ctx.state, "option-#{name}"))

  defp mark_owned(ctx, values) do
    File.write!(Path.join(ctx.state, "option-@stateagent-root"), Keyword.fetch!(values, :root))
    File.write!(Path.join(ctx.state, "option-@stateagent-token"), Keyword.fetch!(values, :token))
    File.write!(Path.join(ctx.state, "option-@stateagent-port"), Keyword.fetch!(values, :port))
  end

  # A real process standing in for the server in the owned session's pane.
  defp start_vm(ctx, trap) do
    File.touch!(Path.join(ctx.state, "session"))
    mark_owned(ctx, root: ctx.root, token: "0000002aabcd", port: "4193")

    port =
      Port.open({:spawn_executable, "/bin/bash"}, [
        :binary,
        :exit_status,
        args: ["-c", trap <> "; echo ready; for _ in {1..300}; do /bin/sleep 0.1; done"],
        env: [{~c"FAKE_STATE", String.to_charlist(ctx.state)}]
      ])

    assert_receive {^port, {:data, "ready\n"}}, 5_000
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true) end)
    File.write!(Path.join(ctx.state, "option-@stateagent-pid"), "#{pid}")
    File.write!(Path.join(ctx.state, "panes"), "live #{pid}\n")
    port
  end

  defp duplicate_root(ctx, hash) do
    root = ctx.root <> "-other"
    bin = Path.join(root, "fake-bin")
    state = Path.join(root, "fake-state")
    File.mkdir_p!(Path.join(root, "scripts"))
    File.mkdir_p!(bin)
    File.mkdir_p!(state)
    File.cp!(ctx.script, Path.join(root, "scripts/server"))

    for name <- ~w(git lsof curl sleep tmux),
        do: File.cp!(Path.join(ctx.root, "fake-bin/#{name}"), Path.join(bin, name))

    env =
      ctx.env
      |> put_env("PATH", bin <> ":/bin:/usr/bin")
      |> put_env("FAKE_GIT_ROOT", root)
      |> put_env("FAKE_GIT_HASH", hash)
      |> put_env("FAKE_STATE", state)

    %{script: Path.join(root, "scripts/server"), env: env}
  end

  defp write_fake(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!/usr/bin/env bash\nset -euo pipefail\n" <> body)
    File.chmod!(path, 0o755)
  end
end
