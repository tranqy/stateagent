# Research: Per-runner persona prompt injection

Question: where can a persisted "persona" (with a per-persona `:layer | :replace`
composition flag) be injected for each of the four runners in
`Stateagent.Runner.Catalog` (native, claude, codex, opencode)?

Researched 2026-09-05. Local file facts cite repo paths; web facts cite official
docs, all fetched on 2026-09-05.

## Summary table

| Runner | Mechanism | Append (`:layer`) | Replace (`:replace`) | Recommended mapping |
|---|---|---|---|---|
| native | In-process: `Stateagent.Agent.SystemPrompt.resolve/2` builds the system string itself | Full support — compose persona text with the resolved default in Elixir | Full support — persona string takes the resolved slot | Both flags map to prompt assembly in `resolve/2`; no runner change needed |
| claude | CLI flag on `claude -p`: `--append-system-prompt` / `--system-prompt` | `--append-system-prompt <text>` appends to the default prompt | `--system-prompt <text>` replaces the entire default prompt | `:layer` → `--append-system-prompt`; `:replace` → `--system-prompt` (both already fit `Runner.Claude.Provider.maybe_system_arg/2`) |
| codex | Config keys via `-c key=value` per invocation (no dedicated CLI flag) | `-c developer_instructions="..."` injects additional instructions | `-c model_instructions_file=/path/to/file` replaces built-in instructions (path to a file, not inline text) | `:layer` → `developer_instructions`; `:replace` → write persona to a temp file + `model_instructions_file`; degraded replace acceptable if not worth the temp-file plumbing |
| opencode | `system` field on `POST /session/:id/message` body | Full support — appended after agent/provider prompt and assembled context | **Not possible per session** — the agent prompt (or provider default) and environment/instruction context are always prepended server-side | `:layer` → `system` field (already wired in `Runner.OpenCode.Provider.prompt/3`); `:replace` must degrade to layering (or define a dedicated opencode agent in its config) |

## 1. native (local codebase)

- `lib/stateagent/agent/system_prompt.ex:62-68` — `resolve/2` precedence:
  1. per-call `system: "..."` binary wins outright;
  2. `system: false` → no system message (`nil`);
  3. `Application.get_env(:stateagent, :system_prompt)` when set;
  4. `default/1` assembled fresh (identity + environment + tool guidance +
     behavioral rules + turn budget, joined by blank lines — `default/1` at
     lines 41-52).
- Composition point for a persona: inside `resolve/2` (or the `Loop.run/2`
  opts it resolves). `:layer` = persona text appended to (or prepended to —
  a design choice for the implementation ticket) whatever the chain resolves;
  `:replace` = persona string takes the resolved slot, shadowing the
  app-config/default chain. The module doc (lines 22-29) already states the
  Session passes `:system` through untouched and stays prompt-agnostic, so the
  Session harness needs no change.
- Runner side: `lib/stateagent/runner/native.ex:23-26` forwards opts to
  `Loop.run/2`, which uses `resolve/2`.

## 2. claude — Claude Code CLI

Source: https://code.claude.com/docs/en/cli-reference (fetched 2026-09-05),
"System prompt flags" section.

- `--system-prompt` — "Replace the entire system prompt with custom text".
- `--system-prompt-file <path>` — "Load system prompt from a file, replacing
  the default prompt".
- `--append-system-prompt` — "Append custom text to the end of the default
  system prompt".
- `--append-system-prompt-file <path>` — "Load additional system prompt text
  from a file and append to the default prompt".
- "All four work in both interactive and non-interactive modes." So they apply
  to `claude -p` stream-json runs — exactly what stateagent launches
  (`lib/stateagent/runner/claude/provider.ex:162`).
- Mutual exclusion/composition: "`--system-prompt` and `--system-prompt-file`
  are mutually exclusive. The append flags can be combined with either
  replacement flag."
- Replacement caveat: `--exclude-dynamic-system-prompt-sections` is "ignored
  when `--system-prompt` or `--system-prompt-file` is set" — a replaced prompt
  also drops the per-session dynamic sections (working directory, environment
  info, memory paths, git-repo flag) that the default prompt carries.
- CLAUDE.md interaction:
  https://code.claude.com/docs/en/agent-sdk/modifying-system-prompts (fetched
  2026-09-05): "CLAUDE.md takes a different path: the SDK reads it and injects
  its content into the conversation as project context, not into the system
  prompt, so it shapes behavior alongside whichever system prompt you choose."
  I.e. CLAUDE.md survives both replace and append; only the built-in system
  prompt is replaced. (Also: the `--bare` flag skips CLAUDE.md discovery
  entirely — CLI reference.)
- Version note: the CLI reference lists no minimum version for the four main
  flags; the sibling subagent variants (`--append-subagent-system-prompt`)
  require v2.1.205+, `--append-subagent-system-prompt-file` v2.1.261+. Facts
  fetched 2026-09-05.
- stateagent today: `lib/stateagent/runner/claude/provider.ex:200-204` maps
  `:system` binary → `--system-prompt <system>` and `:system false` →
  `--system-prompt ""` — i.e. replace semantics already implemented; `:layer`
  only needs the append flag on the same arg position.

## 3. codex — Codex CLI

Sources: https://developers.openai.com/codex/config-file/config-reference and
https://developers.openai.com/codex/developer-commands and
https://developers.openai.com/codex/agent-configuration/agents-md (all fetched
2026-09-05).

- No dedicated `--system-prompt`-style CLI flag exists on `codex exec`; the
  documented mechanism is `-c key=value` config overrides ("Any `-c key=value`
  overrides you pass at the command line take precedence for that invocation"
  — developer commands page). stateagent already uses `-c` for
  `approval_policy` (`lib/stateagent/runner/codex/provider.ex:140`).
- Config reference keys:
  - `instructions` (string): "Reserved for future use; prefer
    `model_instructions_file` or `AGENTS.md`." → do not use.
  - `developer_instructions` (string): "Additional developer instructions
    injected into the session (optional)." → the layer mechanism; usable
    inline per invocation as `-c developer_instructions=<text>`.
  - `model_instructions_file` (path): "Replacement for built-in instructions
    instead of `AGENTS.md`." → the replace mechanism; takes a file path, so a
    `:replace` persona must be written to a file first, then
    `-c model_instructions_file=/path`.
- AGENTS.md is an additional layer, not a replacement: discovered global →
  project → cwd, "concatenates files from the root down, joining them with
  blank lines", capped by `project_doc_max_bytes` (32 KiB default). It shapes
  behavior regardless of which system prompt is active (agents-md page).

## 4. opencode — OpenCode server API

Sources: https://opencode.ai/docs/server/ (last updated Sep 5, 2026) and
source code on the `dev` branch of https://github.com/anomalyco/opencode
(fetched 2026-09-05).

- Documented API: `POST /session/:id/message` body is
  `{ messageID?, model?, agent?, noReply?, system?, tools?, parts }` (Server
  docs, Messages section). Session creation (`POST /session`) takes only
  `{ parentID?, title? }` — no prompt field. `prompt_async` takes the same
  body as `/message`.
- The docs do not state `system` semantics; source settles it.
  `packages/opencode/src/session/llm/request.ts` (`prepare`, dev branch):
  the final system text is assembled as
  `agent.prompt (or provider default prompt) + input.system (assembled
  context: environment, instruction files, MCP instructions, skills) +
  user.system (the HTTP-body field)`, joined with newlines and sent as
  system message(s). The per-message `system` field is therefore strictly
  **appended**, never replacing.
- Consequence: a per-session full `:replace` is not achievable through the
  documented server API — the agent/provider prompt and the assembled context
  always precede it. The only replace-shaped lever is config-level: give the
  session a custom agent whose definition sets `prompt` (which then replaces
  the provider default prompt at `request.ts`), but the environment/instruction
  context is still appended after it, so even that is not a clean replace.
- stateagent today: `lib/stateagent/runner/open_code/provider.ex:72` already
  puts `"system"` on the message body from `opts[:system]` — layering is
  already wired.

## Runner where `:replace` is impossible

- **opencode** — full per-session replace is impossible via the documented
  API; the flag must degrade to layering there (or the persona maps to a
  dedicated opencode agent/config, which is outside the session API).
- **codex** — replace is possible but file-mediated (`model_instructions_file`
  needs a path), so a stateagent implementation must stage the persona text in
  a file per invocation; if that is judged not worth it, codex also degrades
  to layering (`developer_instructions`).
- **native** and **claude** — both composition modes are fully supported.
