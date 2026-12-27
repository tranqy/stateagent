# Security

Stateagent is an as-is reference project for one trusted operator on a machine
they control. It is not hardened for multiple users or for the open internet.
Treat access to the Observatory as shell access to the machine: it can start
agent sessions, approve tool calls, run Bash and browse directories.

## Before you run it

- **Bypass modes need an OS sandbox.** The Claude and Codex runners offer modes
  that turn off permission checks. Use them only inside a container, a virtual
  machine or another sandbox. Stateagent does not provide one.
- **Treat OpenCode like a bypass mode.** By default it allows almost everything
  without asking, including commands and files outside the project. Set its
  [permissions](https://opencode.ai/docs/permissions/) before you use it.
  Stateagent shows no warning for it.
- **The native Bash tool is not sandboxed.** It runs as the server's user and can
  reach everything that user can. In a session, an operator has to approve each
  call; a call nobody answers is denied after five minutes.
- **`read_file` and `list_dir` stay inside the workspace, and need no approval.**
  They refuse absolute paths, `..` and any path that goes through a symbolic link.
  The check runs just before the file is opened, so a program that swaps a folder
  for a link at that moment can still get past it. Hard links are not detected.
- **Code that calls the loop directly decides for itself.** The approval prompt
  belongs to sessions. `Stateagent.Agent.Loop.run/2` without an `:on_permission`
  function denies every tool that needs approval; with `on_permission: :allow` it
  runs whatever command the model writes, without asking.
- **Cancelling does not undo or catch everything.** A background process whose
  parent command has already exited keeps running. Where Stateagent can't identify
  processes, a cancel or timeout may stop nothing and only log a warning. That
  happens when `ps` or, on Linux, parts of `/proc` are blocked, as they can be in
  a container or sandbox.
- **Stop the server properly.** After <kbd>Ctrl-C</kbd> twice, a closed terminal or
  `kill -9`, approved commands and the OpenCode server keep running. The README
  explains [how to stop it](README.md#stopping-the-server) and what to do if you
  didn't.
- **Claude, Codex and OpenCode control their own permissions.** Their tool calls
  do not go through Stateagent's approval gate.
- **Prompt injection is possible.** Files, web pages and tool output are fed to
  the model and can steer it. Read each tool call before approving it, and don't
  point an agent at untrusted content with checks turned off.

## Network exposure

- Every Observatory request needs a login token or HTTP Basic credentials,
  including requests from `127.0.0.1`. See the README for how to log in.
- The server speaks plain HTTP. If you expose it beyond the machine, put a proxy
  with TLS in front. There is no rate limiting or lockout, so use a long random
  token or password.
- `opencode serve`, when Stateagent starts it, listens on `127.0.0.1:4096`
  without a password. Any process or user on the machine can use it, also after
  Stateagent is gone if it was not stopped properly.
- The development configuration commits its `secret_key_base`. Use production
  mode with your own `SECRET_KEY_BASE` for anything other people can reach.

## Stored data

Sessions are stored unencrypted in a local SQLite database: prompts, model
requests and responses, commands, tool input and output, and screenshots.

**Do not rely on redaction.** Stateagent does not search text for secrets. It only
replaces values in structured data whose field name looks sensitive, such as
`api_key`, `password`, `token` or `authorization`, and only in some records:

| Record | Redacted by field name |
| --- | --- |
| Tool results, when they are structured data | Yes |
| OpenCode's HTTP traffic | Yes, except in error messages |
| Model catalogs, delegation records and browser messages | Yes |
| Output lines of the Claude Code and Codex CLIs | No, each line is stored as text |
| Tool input, including Bash commands | No |
| Prompts, and requests to and responses from the model | No |

So a key in a file the agent reads, in a command, or in a command's output is
stored in full, and is sent to the model provider as well. Treat the database, any
copy or export of it, and the `.observatory_token` file next to it as secrets.

Only the token file is protected: it is readable by you alone. The database gets
your default permissions, which often let other users on the machine read it. Keep
the checkout in a private folder, or run `chmod 600 stateagent_dev.db*`.

## Reporting a vulnerability

Use **Report a vulnerability** on the repository's **Security** tab. Please don't
open a public issue. There is no guaranteed response time, and only the latest
commit on the default branch gets fixes.
