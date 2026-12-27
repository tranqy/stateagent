# Stateagent

Stateagent is an inspectable agent runtime, written in Elixir. It runs coding
agents as supervised processes and records what they do in an append-only event
log. Its web UI, the Observatory, lets you start sessions, approve tool calls and
follow each step live or later.

It is a reference project for people who want to see how an agent runtime works,
or to try ideas in one: how to supervise agents, log them, delegate between them,
and keep a long conversation within its context limit. If you mainly want one
polished app for all your coding agents, there are
[many others](https://agent-orchestrators.com/).

It can drive four kinds of agent from the same screen:

| Runner | What it needs | Who approves tool calls |
| --- | --- | --- |
| Native | An API key for an OpenAI-compatible endpoint | You, in the Observatory |
| Claude Code | The `claude` CLI, installed and logged in | Claude Code's own permission mode |
| Codex | The `codex` CLI, installed and logged in | Codex's own sandbox and approval policy |
| OpenCode | The `opencode` CLI, installed and logged in | Nobody, unless you configure OpenCode's permissions |

You need at least one of them. All four write to the same event log.

The native runner is Stateagent's own agent loop. It can delegate work to other
agents, and it can send the model either the whole conversation or a compacted
version. An evaluation harness (`eval/`) compares the two.

There are also reusable personas and an experimental Firefox extension
(`browser_extension/`).

> [!WARNING]
> Anyone who can open the Observatory can run commands on your machine. Read
> [SECURITY.md](SECURITY.md) before you expose it or turn off permission checks.

## Quick start

You need Elixir 1.20 with Erlang/OTP 29 (the versions CI uses), a C compiler and
`git`. The database is SQLite, so there is no server to install.

From the repository root:

```bash
mix setup
export FIREWORKS_API_KEY=...   # only for the native runner
mix phx.server
```

The server prints a login link, `Observatory: http://127.0.0.1:4000/observatory?token=...`.
Open it in your browser.

To stop it, don't press <kbd>Ctrl-C</kbd>; see
[Stopping the server](#stopping-the-server).

Without `FIREWORKS_API_KEY` the server logs a warning and starts anyway. You can
still use the Claude Code, Codex and OpenCode runners.

### Your first session

1. Open **Projects** and choose **New project**. Give it a name and the folder
   the agent should work in.
2. Go back to **Sessions**. Write a prompt, then pick a runner, model and
   permission mode, and your project as the workspace. For OpenCode, press
   **Start server** first; the model list is empty until its server runs.
3. Start the session and open it to follow its events. With the native runner,
   tool calls that need approval wait there for you.

## Configuration

| Variable | Purpose |
| --- | --- |
| `FIREWORKS_API_KEY` | API key for the native runner. Required in production. |
| `PORT` | HTTP port. Defaults to 4000 with `mix phx.server`. |
| `OBSERVATORY_TOKEN` | Login token. Generated on first boot if unset. |
| `OBSERVATORY_USERNAME`, `OBSERVATORY_PASSWORD` | Use HTTP Basic auth instead of the token. Set both. |
| `SEAM_JUDGE_API_KEY` | API key for the optional context-compaction judge, which is off by default. |
| `DATABASE_PATH`, `SECRET_KEY_BASE`, `PHX_HOST` | Production only. All three are required. |

`PHX_HOST` is the host name you open the site under. In production, open it at
`https://<PHX_HOST>` through a TLS proxy that passes on the `Host` and
`X-Forwarded-Proto` headers. Under any other name, including the `127.0.0.1` in
the printed login link, the page loads but its buttons do nothing.

The native runner uses Fireworks by default. To use another OpenAI-compatible
endpoint, change `base_url` and `model` under `config :stateagent, :llm` in
`config/config.exs`. `FIREWORKS_API_KEY` is still the variable that holds the key.

By default the folder picker can browse this repository, your home directory
and, on macOS, `/Volumes`. To limit it, set
`config :stateagent, :project_browse_roots`; see
`lib/stateagent/projects/directory_browser.ex`.

## Development server

`scripts/server` runs the server in the background and needs `tmux`. It picks a
tmux session name and a free port in `4100..4199` from the checkout's path, so
several checkouts can run side by side without controlling each other's server.

```bash
scripts/server start
scripts/server status
scripts/server logs
scripts/server restart
scripts/server stop
```

Use `scripts/server attach` to watch the server's own terminal; detach with
<kbd>Ctrl-b</kbd>, then <kbd>d</kbd>. It shows the log and is not an IEx prompt.
If you need one, stop this server and run `iex -S mix phx.server` instead.

Run `scripts/server config` to see the selected port and server URL. The script
marks the tmux sessions it starts, and refuses to control one that it did not
start or that belongs to another checkout.

To use a specific port, set `PORT`, for example `PORT=4000 scripts/server start`.
An occupied explicit port is refused; the wrapper never adopts or terminates an
external listener. `STATEAGENT_SERVER_SESSION` overrides only the validated
tmux session name.

`STATEAGENT_SERVER_URL` changes the base URL the script uses for its health
check and for the login link it prints. **The health check sends your Observatory
token or Basic credentials to that URL**, so point it only at your own
Observatory, and use `https://` unless it is on this machine. It does not change
the port Phoenix listens on.

### Stopping the server

`scripts/server stop` and `restart` ask the server to shut down and wait for it.
The OpenCode server and any commands it started are then stopped too. If that
takes more than about 40 seconds, the script kills the server and says so.

If you started it with `mix phx.server`, send it a normal termination signal from
another terminal, with your own port if it is not 4000:

```bash
kill $(lsof -t -iTCP:4000 -sTCP:LISTEN)
```

In IEx, run `System.stop()`.

**Don't stop it with <kbd>Ctrl-C</kbd> twice, by closing the terminal or with
`kill -9`.** Then nothing is cleaned up: approved commands keep running, and so
does the OpenCode server, which has no password. To find that server, run
`lsof -nP -iTCP:4096 -sTCP:LISTEN`, then `kill` its PID. Look for leftover
commands with `ps` and stop them the same way.

## Logging in to the Observatory

The Observatory is the operator's control plane: it can start agent sessions,
approve tool calls and browse directories. Every request needs a credential,
including requests from `127.0.0.1`. A same-host proxy such as `tailscale serve`,
nginx, ngrok or socat makes every remote request look like loopback, so the
client address proves nothing.

By default, Stateagent uses a login token, as Jupyter does:

- At boot the server logs a login link once:
  `Observatory: http://127.0.0.1:PORT/observatory?token=...`.
  `scripts/server start` prints the same link.
- Open the link in a browser. The server stores a signed session cookie and
  redirects to the same page without the token, so the token does not stay in
  the address bar or history.
- Local tools can send `Authorization: Bearer <token>` instead.
- The token is the `OBSERVATORY_TOKEN` environment variable if it is set.
  Otherwise the server generates a random token on first boot and stores it in
  a file next to the database, with mode `0600`. In development that file is
  `stateagent_dev.observatory_token` in the checkout root. The server reuses
  the token across restarts.
- To rotate the token, change `OBSERVATORY_TOKEN` or delete the token file,
  then restart the server. Rotation logs out every existing session.

If you set both `OBSERVATORY_USERNAME` and `OBSERVATORY_PASSWORD`, the server
uses HTTP Basic auth with those credentials instead of the token. In
production, setting them is also what makes the server bind on all interfaces.
Without them, it binds to loopback only.

**Use TLS if you expose the Observatory beyond this machine.** The server
itself speaks plain HTTP. Without TLS, the token, the session cookie and Basic
credentials all cross the network in clear text. Put a TLS-terminating proxy
in front, such as `tailscale serve`, Caddy, or nginx with a certificate. Requests
that come through the proxy still need the credential. There is no rate limiting
or lockout, so use a long random token or password.

## OpenCode server

The OpenCode runner needs a local `opencode serve` process. Stateagent handles
this lifecycle from the Observatory:

- Press **Start server** on the Sessions page before your first OpenCode
  session. Models come from the running server, so without it there is nothing to
  choose and the session can't start.
- The server panel shows whether the process is managed by Stateagent,
  externally managed, or stopped.
- Stateagent shows a Stop button and PID only for a process it launched.
- Externally managed OpenCode servers are used but never terminated by the app.
- An OpenCode server that Stateagent launched stops with it only if you
  [stop Stateagent properly](#stopping-the-server). Otherwise it keeps running
  without a password, and the next start treats it as externally managed.

Use the Observatory controls instead of launching a second OpenCode server on
port 4096.

## Firefox extension

The extension in `browser_extension/firefox` is an experiment. It lets code
running in the server read and navigate one tab that you attach. Agents have no
browser tools yet, so you drive it from IEx:

1. Stop any other Stateagent server, then run `iex -S mix phx.server`.
2. In Firefox, open `about:debugging`, choose **This Firefox**, then **Load
   Temporary Add-on**, and pick `browser_extension/firefox/manifest.json`.
3. In IEx, create a pairing code. It works once and expires after two minutes:

   ```elixir
   Stateagent.Browser.Broker.issue_pairing()
   ```

4. Click the extension's toolbar button, enter the server URL and the code, and
   press **Save & connect**. Accept the permission prompt.

The [browser-host operator guide](docs/browser-host-operator-guide.md) continues
from there: attaching a tab, taking a snapshot from IEx, updating, revoking a
host, and error codes.

## Known limitations

These are the ones most likely to surprise you. The
[full list](docs/known-limitations.md) has the rest.

- **Not every process is stopped.** If a command starts a background process and
  exits, that process keeps running after a cancel or timeout.
- **<kbd>Ctrl-C</kbd> leaves processes behind.** So does closing the terminal. See
  [Stopping the server](#stopping-the-server).
- **Transcripts contain secrets.** Prompts, commands, file contents and most tool
  output are stored as they are. See [SECURITY.md](SECURITY.md#stored-data).
- **Only native sessions can be resumed** once their process has ended, and not
  if they ended with an error.
- **A persona's tool allowlist works only with the native runner.** Other runners
  refuse to start with one, and delegated children do not inherit it.
- **Token totals count only the native and OpenCode runners.** Claude Code and
  Codex sessions show zero.
- **Real agents and a real Firefox are only checked by hand.** The automated tests
  use stand-ins, so a new version of a CLI or browser can break something they
  don't catch.
- **macOS and Linux only.** Automated tests run on Linux only; the
  process tests were also run by hand on a Mac.

## Working on the code

```bash
mix test        # tests only
mix precommit   # formatting, linting, coverage and type checks
```

- [CONTEXT.md](CONTEXT.md) defines the project's terms.
- [Runner and harness boundary](docs/runner-harness-boundary.md) explains how
  runners plug in.
- [Browser-host operator guide](docs/browser-host-operator-guide.md) covers the
  Firefox extension.
- The Observatory's **Guide** page walks through the design and links to the code.

## Security

Access to the Observatory is equivalent to shell access to the machine. Read
[SECURITY.md](SECURITY.md) before exposing it or using a bypass mode.

## Status and license

This is a reference project, shared as is and without support. It is licensed
under the [Apache License 2.0](LICENSE).
