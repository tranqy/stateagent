# Known limitations

What does not work yet, or works in a way you might not expect. Security limits
are in [SECURITY.md](../SECURITY.md).

## Platforms and testing

- Stateagent runs on macOS and Linux. Automated tests run on Linux only.
  The tests that start and stop real processes were also run by hand on a Mac, on
  2026-12-26, and passed.
- Automated tests use stand-ins for Claude Code, Codex, OpenCode and Firefox, so a
  new version of any of them can break something the tests don't catch.
- Delegation to real Claude Code, Codex and OpenCode (1.19.5) children was checked
  by hand on 2026-12-27, with one small task each. The parent's model was scripted.
  Longer tasks and cancelling a real child were not tried.
- The Firefox extension was checked by hand in Firefox 163 on 2026-12-27: pairing,
  attaching, snapshot, screenshot and detaching. Navigation and reconnecting after a
  server restart were only tested with a simulated browser.

## Processes

- Cancelling a session, or a command reaching its time limit, stops the command
  and everything still running under it. If a command starts a background process
  and exits, that process can no longer be found and keeps running.
- Stateagent uses `ps` to make sure that it stops the right process. If `ps` can't
  run, for example inside an OS sandbox, it logs a warning and stops nothing. The
  same happens on Linux if it can't read the boot time from `/proc/stat` or the
  boot ID in `/proc/sys/kernel/random`, which some containers and sandboxes hide.
- If you stop Stateagent with <kbd>Ctrl-C</kbd> twice, by closing the terminal or
  with `kill -9`, nothing is cleaned up. The OpenCode server, which has no password,
  and running Bash commands keep going until you stop them yourself. Claude Code and
  Codex processes are recorded, and the next start tries to stop them. See
  [Stopping the server](../README.md#stopping-the-server).
- `ps` reports start times in whole seconds. If the system reuses a process ID
  within the same second, Stateagent can't tell the two processes apart.
- If a session's process is killed from inside the Erlang VM, the turn it was
  running can carry on until it finishes.
- If Claude Code or Codex prints faster than Stateagent can store events, the
  output waits in memory. Nothing limits it before the turn's deadline.

## Sessions

- `list_dir` has no limit on its output. If the native model lists a folder with
  tens of thousands of entries, all the names are stored and sent to the model
  provider, which costs tokens and can exceed the model's context window.
- Only native sessions can be resumed after their process ends. Claude Code, Codex
  and OpenCode keep the conversation themselves, and Stateagent can't pick it up
  again. The **Resume** button still appears for them and explains this.
- A session that ended with an error has no **Resume** button.
- If the native model's last answer was cut off by its length limit, that answer
  is missing from the conversation after a resume.
- Starting two sessions with the same session ID at the same moment, from code, can
  mix their workspace and settings. The Observatory gives each session its own ID.
- `Agent.await_idle/2` can wait longer than the timeout you give it if the session
  is busy, for example while it is being cancelled.
- A prompt that starts with `-` may be read as an option by the Claude Code or
  Codex CLI, because it is passed as a plain argument.

## Personas

- Only the native runner can enforce a tool allowlist. Claude Code, Codex and
  OpenCode sessions refuse to start with such a persona.
- Delegated children get the persona's text, but not its tool allowlist or its
  permission mode.
- With Codex, a persona that replaces the system prompt is written to a file in the
  system's temporary folder. The file stays there, and its permissions follow your
  umask, so other users on the machine may be able to read it.

## Delegation

- Delegations are not picked up again when Stateagent restarts. A child that was
  running still shows as running in its parent until you cancel it.
- When such a child is restored from code, one that had not finished is marked as
  failed. The reason given can be an error it would have recovered from.
- If the part of Stateagent that manages delegations crashes while a child is
  starting, a cancel sent before the child exists does not stop it from starting.
- A child that waits for your approval across a restart looks up its own list of
  runners and models to delegate to, instead of using its parent's.
- Approving a child takes a few seconds, because the runner is checked twice.

## Observatory

- The "live" badge in the sessions list can be out of date until that session's
  next event. The session's own page is correct.
- Token totals leave out Claude Code and Codex. Their usage is in the raw events.
- The firehose with **show llm.token** on does not show new tokens as they arrive.
  They appear after a reload.
- The number of hidden tokens on a session's **Raw events** tab can be wrong: after
  you show and hide tokens, or if you open the page while the model is answering.
- After you load earlier raw events in a long session, the oldest rows may not
  expand.
- Opening a very long session is slow, because the page reads all its events.
- In a release build, the source links in the **Guide** lead back to the Guide,
  because a release does not contain the source files. They work in a checkout.

## Firefox extension

- Agents have no browser tools. You attach and use a tab from IEx, as the
  [operator guide](browser-host-operator-guide.md) describes.
- If the server fails to save the event for a new pairing, the code is used up
  anyway. Create another one.
- After the server's browser component restarts, the extension shows Connected
  until it next sends something, and then reconnects.
- A connection can send a message of up to 8 MB in small pieces, although a single
  piece is limited to 264 KB.
- A page can only be captured while it is the visible tab. The
  [extension README](../browser_extension/firefox/README.md#honest-limitations)
  lists what Firefox itself does not allow.

## Evaluation

- `mix eval_probe` reports wrong numbers for a turn that summarized its context more
  than once: later summaries get the first one's status, tokens and duration.
