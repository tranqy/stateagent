---
name: provider-update
description: Audit or refresh Stateagent external-provider protocol compatibility using reviewed probes and golden fixtures. Use for Claude, Codex, or OpenCode protocol drift and adapter compatibility work; do not use for provider configuration, routine runtime debugging, or maintenance scheduling.
---

# Provider Update

Choose the least-mutating outcome that answers the request:

- **Audit:** compare checked-in evidence and fixtures and write a report. This is the default when changes or provider access were not requested.
- **Fixture refresh:** curate authorized, already-collected probe evidence into a new versioned golden fixture.
- **Adapter remediation:** change the smallest affected parser/adapter boundary after reviewed evidence proves incompatible protocol drift.

Do not turn an audit into a refresh or remediation merely because a difference exists.

## Establish scope and authorization

Identify the selected provider(s), expected version or evidence, requested outcome, and permitted side effects. Read the repository `AGENTS.md`. Then read only:

- [`docs/provider-probes.md`](../../../docs/provider-probes.md) for probe inputs and safety;
- [`docs/provider-fixtures.md`](../../../docs/provider-fixtures.md) for fixture identity and promotion;
- the selected entries in `priv/provider_fixtures/manifest.json`;
- affected fixtures, provider/adapter code, and tests only when the selected mode needs them.

Audit and comparison can be read-only. Running a provider executable or HTTP probe, using authenticated or billable access, replacing fixtures, changing adapters, committing, pushing, and opening a PR each require authorization from the user's task. Never infer one permission from another. Do not touch Repo, the development database or server, provider configuration, or personal Codex configuration.

If live sampling is authorized, keep it bounded and non-billable by default. `mix provider.probe` may inspect installed CLIs or an already-running loopback OpenCode server; it never authorizes starting a server or generating a model conversation. Stop before any credentialed, network, or paid operation not explicitly authorized.

## Validate evidence before comparison

Use `mix provider.probe` for bounded collection and sanitization and `mix provider.fixtures.validate` for the checked-in corpus. Do not reimplement their parsing, sanitizer, schema, process limits, or HTTP safety.

Reject evidence as a refresh source when it is unavailable, malformed, capped, timed out, HTTP-failed, secret-bearing, or contains credential/header/cookie carriers, adapter-private invocation values, absolute local paths, host-specific paths, timestamps, or other volatile identity. Redaction markers do not make private carriers acceptable. Treat every probe artifact as `launchable: false`; it is review evidence, never a runtime capability catalog.

Compare parsed JSON semantics, not formatting or JSONL line layout. Match by provider, upstream version, protocol, and fixture name. Record added, removed, and changed protocol fields or record types; ignore only known volatile data already excluded by the probe and fixture contracts. If evidence cannot establish a safe conclusion, report the gap and stop.

## Decide and act

- **No semantic drift:** leave fixtures and adapters unchanged; report compatibility.
- **Compatible new evidence:** with refresh authorization, add a new version directory and manifest identity. Preserve the prior version as `historical` when replay compatibility is intentional. Never rewrite history to disguise drift.
- **Incompatible drift:** identify the exact parser/adapter contract and focused tests affected. With remediation authorization, make the narrowest change that preserves normalized events and raw-wire observability through `Stateagent.Events`. Do not invent semantics for legacy wire records.
- **Unsafe or incomplete evidence:** make no product or fixture change. Report the rejection and the minimum safe next evidence needed.

Never mutate adapters or fixtures just to demonstrate this skill. [`docs/provider-compatibility.md`](../../../docs/provider-compatibility.md) holds the provider matrix and upgrade cadence.

## Verify

For an audit, run `mix provider.fixtures.validate` and the smallest relevant fixture/adapter tests. For a refresh or remediation, also run affected tests, `mix compile --warnings-as-errors`, `mix precommit`, standalone `mix test`, and `git diff --check`. Automated evaluation must use checked-in fixtures, stubs, or isolated temporary copies—never live providers.

Review the diff for secrets, private or personal paths, volatile values, overbroad routing, fixture-history loss, unauthorized mutations, event-spine bypasses, and unrelated changes. Stop on any failure; do not present partial validation as success.

## Compatibility report

Return a stable Markdown report with these headings in order, using `None` where appropriate:

1. `Scope` — selected provider, expected/observed upstream version, and mode.
2. `Evidence` — probe/fixture identities and provenance; explicitly mark unavailable or rejected inputs.
3. `Semantic changes` — added, removed, or changed protocol shapes, or `None`.
4. `Adapter impact` — affected boundaries and event behavior, or `None`.
5. `Changes made` — fixture/code paths changed, or `None (read-only audit)`.
6. `Verification` — exact checks and outcomes.
7. `Safety` — no-live-call status, sanitization/validation result, and history preservation.
8. `Unresolved gaps` — missing evidence or uncertainty.
9. `Recommended next action` — one bounded action, or `None`.

Keep evidence identities repository-relative and deterministic. Do not include raw secrets, opaque invocation values, local staging paths, host names, or timestamps.

Example requests: “Use `$provider-update` to audit the current Codex fixtures offline” or “Use `$provider-update` to review this authorized Claude probe artifact for a fixture refresh.”

Stop after the requested report or authorized delivery boundary. Do not schedule future runs, expand the provider matrix, make live calls to fill gaps, or begin follow-on work.
