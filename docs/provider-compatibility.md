# External provider compatibility and stewardship

This document is the canonical compatibility view for Stateagent's Claude Code,
Codex, and OpenCode runners. It records what the repository can demonstrate; it
is not a promise that every installed or future upstream release works.

## How to read the evidence

Keep these four facts separate:

1. **Reviewed fixture evidence** is a sanitized, version-labelled protocol shape
   in `priv/provider_fixtures`. It preserves reviewed history and is always
   non-launchable evidence.
2. **Automated compatibility** means checked-in fixtures and stubs pass through
   today's validators, parsers, adapters, selection policy, and event assertions.
   No provider is contacted by those tests.
3. **Runtime discovery** asks the installed CLI or already-running OpenCode
   instance for a current capability catalog. Only a fresh, available catalog—or
   a deliberate adapter fallback where documented below—can participate in
   selection. Stale, unknown, and unsupported selections fail closed.
4. **Operator verification** is optional, explicitly authorized observation of a
   real installation. It can increase confidence for that environment, but does
   not turn a fixture version into a support range or authorize billable work.

The reviewed versions below are evidence labels, not minimums, maximums, or the
only supported releases.

## Compatibility matrix

| Runner | Reviewed fixture evidence | Protocol and runtime discovery | Public identity and permissions | Continuation, events, and wire evidence | Automated verification | Known gaps |
| --- | --- | --- | --- | --- | --- | --- |
| Claude Code | Current `2.1.0`: `cli-evidence` and `stream-json` | CLI `--version` and `--help`; project Claude settings narrow an installed-alias plus versioned documented catalog. Discovery failures may use the deliberate documented catalog; missing CLI or unsafe settings remain unavailable/unknown. | Runner-scoped model IDs; adapter-private values become exact `--model` arguments. Permission choices come from `--permission-mode`; broader modes require selection confirmation according to their normalized consequences. Account entitlement is not discovered or claimed. | Opaque Claude session ID resumes with `--resume`. Normalized turn/LLM/tool events coexist with every stream line captured as `runner.raw`. | Fixture validator and `Stateagent.ProviderFixtureTest`; Claude discovery, adapter, selection-policy, and persistence suites. | No stable non-interactive model-list command; documented catalog and installed help may lag entitlement or upstream behavior. External tool permissions remain provider-managed. |
| Codex | Current `0.91.0`: `cli-app-server-evidence` and `exec-jsonl`; historical `exec-jsonl-legacy` replay evidence | CLI version/help plus bounded app-server `model/list`. A failed non-missing discovery may use the curated catalog; a missing executable is unavailable. | Runner-scoped app-server IDs map to opaque model values. Curated permission modes map to sandbox plus approval policy, or the dedicated unrestricted bypass; broad consequences require selection confirmation. | Opaque thread ID resumes with `exec ... resume`. Normalized command, MCP, and web-search events preserve exact JSONL records as `runner.raw`; legacy records remain raw-only where semantics are not known. | Fixture validator and `Stateagent.ProviderFixtureTest`; Codex app-server, discovery, adapter, selection-policy, and persistence suites. | Curated permission combinations and fallback model require review when CLI flags or app-server schemas change; checked-in replay does not prove an installed release. |
| OpenCode | Current `1.0.170`: `server-http-evidence` and `server-http` | HTTP against an already-running loopback server: health/config/provider endpoints for probes; directory-scoped `/config/providers` and `/config` for runtime discovery. There is no cross-provider fallback catalog: unavailable discovery stays unknown and non-launchable. | Public IDs are `providerID/modelID`; the opaque request selector is built only inside the adapter. The only accepted permission mode is instance/provider-managed, so competing ambient permission options fail closed. | Opaque OpenCode session ID selects create or continuation HTTP flow. Normalized turn/LLM events coexist with request/response wire captured as `runner.raw`. | Fixture validator and `Stateagent.ProviderFixtureTest`; OpenCode discovery, HTTP server boundary, adapter, selection-policy, and persistence suites. | Requires an already-running reachable instance for discovery; Stateagent does not invent providers or claim server-side permission equivalence. |

Run the repository evidence checks without contacting a provider:

```console
mix provider.fixtures.validate
mix test test/stateagent/provider_fixture_test.exs
mix test test/stateagent/runner/claude_test.exs test/stateagent/runner/codex_test.exs test/stateagent/runner/open_code_test.exs
mix test test/stateagent/runner/capability_discovery_test.exs test/stateagent/runner/selection_policy_test.exs
```

See [Provider protocol probes](provider-probes.md) for the bounded staging
contract, [Golden provider fixtures](provider-fixtures.md) for promotion and
validation, [Runner and harness boundary](runner-harness-boundary.md) for stable
ownership, and [Model and permission selection acceptance](model-permission-selection-acceptance.md)
for the cross-layer test map. The repository-local `$provider-update` workflow
is defined in [`.agents/skills/provider-update/SKILL.md`](../.agents/skills/provider-update/SKILL.md).

## Ownership boundary

- Provider adapters own upstream CLI/HTTP translation, opaque model and
  permission values, continuation handles, and raw wire emission.
- `Stateagent.Runner`, `Stateagent.Agent.Session`, and the normalized
  `Stateagent.Events` spine remain provider-neutral. The harness stores opaque
  continuation state unchanged and never invents provider semantics.
- `mix provider.probe` collects bounded, deterministic, sanitized staging
  evidence. It does not create runtime catalogs or model conversations.
- `priv/provider_fixtures` and `mix provider.fixtures.validate` preserve reviewed,
  versioned history and replay compatibility.
- `$provider-update` coordinates read-only audit, authorized fixture refresh, or
  narrowly authorized adapter remediation and returns its nine-section report.
- Maintainers approve evidence promotion, semantic interpretation, adapter
  changes, historical status, and the final compatibility report.

## Review cadence and triggers

The owning maintainer reviews this matrix and the current manifest **at least
once every calendar quarter**, even when no upstream change is known. Run an
additional `$provider-update` audit when any of these events occurs:

- an upstream CLI/server release is proposed for use or changes version, help,
  protocol documentation, JSON/JSONL/NDJSON, JSON-RPC, or HTTP schema;
- discovery, fixture validation, parser, adapter, selection, continuation, or
  raw-wire tests fail or begin using fallback unexpectedly;
- an upstream security notice or permission/sandbox/approval behavior changes;
- operators report an unknown/stale catalog, rejected selection, changed
  continuation behavior, or normalized/raw event mismatch.

Audit is read-only by default. Running an executable or HTTP probe, collecting
new wire evidence, using credentials or billable access, promoting fixtures,
changing an adapter, pushing, or opening a PR each requires explicit authority.
Stop and escalate without changing product or fixtures when evidence is
unavailable, unsafe, ambiguous, malformed, capped, timed out, credentialed, or
potentially billable. Also stop if the proposed interpretation would expose a
secret/private invocation value, erase historical evidence, invent normalized
semantics, weaken permission behavior, or change the Runner/event contracts.

## Provider upgrade checklist

1. Invoke `$provider-update` in **audit** mode for the named provider and expected
   version. Record scope, authorization, current manifest identities, and gaps.
2. Run `mix provider.fixtures.validate` and the smallest relevant fixture,
   discovery, adapter, continuation, selection, and event tests. Compare parsed
   semantics, not formatting.
3. If current evidence is insufficient, stop. With separate authorization only,
   use `mix provider.probe` and the bounded procedure in
   [Provider protocol probes](provider-probes.md). Never start OpenCode, contact
   non-loopback services, authenticate, or generate a model turn implicitly.
4. Reject unsafe or incomplete staging evidence. Otherwise, manually review it
   for credentials, headers/cookies, private invocation carriers, local paths,
   timestamps, and volatile identity.
5. With fixture-promotion authority, add a new provider/version identity and
   update the manifest. Preserve older fixtures; mark intentional replay evidence
   historical instead of rewriting it.
6. If reviewed evidence proves incompatible drift, switch `$provider-update` to
   **adapter remediation** only with explicit authority. Change the narrowest
   provider parser/adapter boundary while preserving normalized events and exact
   raw wire. Do not alter the Runner contract to mirror upstream churn.
7. Run focused tests, `mix compile --warnings-as-errors`, `mix precommit`, a
   standalone `mix test`, and `git diff --check`. Automated verification uses
   fixtures, stubs, or isolated copies only.
8. Produce the `$provider-update` nine-section compatibility report, including
   rejected evidence, semantic differences, adapter/event impact, commands and
   results, gaps, risks, and the recommended next action.
9. Obtain human review for evidence promotion and semantic/permission changes;
   merge only after approval. Then update this matrix with the new evidence label,
   protocol status, verification map, gaps, and review reference.
