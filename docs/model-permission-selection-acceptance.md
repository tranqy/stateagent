# Model and permission selection acceptance

This matrix is the durable verification map for model and permission selection. All provider,
network, and process boundaries named below are stubbed; the suite never calls a
live model API, Claude Code, Codex, or OpenCode instance.

## Cross-layer contract

| Contract | Automated evidence |
| --- | --- |
| Native, Claude Code, Codex, and OpenCode expose runner-scoped public model and permission IDs | `Stateagent.Runner.CapabilityDiscoveryTest`; `StateagentWeb.Observatory.SessionsLiveTest` runner-switching, Claude grouping, permission-mode, and OpenCode provider-managed tests |
| Resolution is independent per kind and follows session override → runner default → harness default → provider default | `Stateagent.Runner.SelectionPolicyTest`: “resolves session, runner, harness, and provider precedence independently per kind” and “the first configured default is authoritative…”; `StateagentWeb.Observatory.SessionsLiveTest` default-preview tests |
| Discovery failure has a deliberate runner-specific fallback; retained prior snapshots are stale and cannot launch | `Stateagent.Runner.CapabilityDiscoveryTest` native/Claude/Codex/OpenCode degradation tests; `Stateagent.Runner.CapabilityDiscoveryTest`: “failed refresh retains the prior exact snapshot as stale”; `StateagentWeb.Observatory.SessionsLiveTest`: stale/unavailable and curated-fallback tests |
| Successful launch order is `selection.requested` → `selection.capabilities` → model `selection.validated` → permission `selection.validated` → `selection.confirmation` → `selection.resolved` → `workspace.resolved` → `session.started` | `Stateagent.Agent.SelectionPersistenceTest`: “fresh sessions persist runner-scoped requests and sources without provider values” |
| Preview drift, stale/unsupported values, invalid acknowledgement, semantic drift, and restoration drift end at `selection.rejected` before workspace materialization or provider work | `Stateagent.Agent.SelectionPersistenceTest` preview, stale, unsupported restoration, mapping drift, acknowledgement drift, and permission-semantics tests; `Stateagent.Agent.NativeDiscoveryTransportTest` enforcement tests; Claude/Codex/OpenCode policy-conflict tests |
| The chooser and session detail display the same requested/effective public IDs and sources returned by the durable fold | `StateagentWeb.Observatory.SessionsLiveTest`: “persists only submitted public selection ids and renders both on the session page”; `Stateagent.SelectionsTest` fold tests |
| Capability evidence is observable but recursively redacts credential-bearing keys; opaque adapter values never enter selection/session events or picker HTML | `Stateagent.Agent.SelectionPersistenceTest` capability-evidence and persistence tests; `Stateagent.SelectionsTest` struct-redaction test; `StateagentWeb.Observatory.SessionsLiveTest` picker/session tests; `Stateagent.Runner.CapabilityDiscoveryTest` Claude/OpenCode secret tests |
| Broad access requires a fingerprint- and workspace-bound confirmation; missing, false, or rebound acknowledgement cannot launch | `Stateagent.Runner.SelectionPolicyTest`: acknowledgement binding test; `Stateagent.Agent.SelectionPersistenceTest` direct launch and rebound tests; `StateagentWeb.Observatory.SessionsLiveTest` confirmation/reset/bypass tests |
| Runtime denial never executes the tool and continuation remains possible | `Stateagent.Agent.SessionTest`: permission-gate deny and allow tests; `StateagentWeb.Observatory.SessionLiveTest`: approval card denial and causal provenance tests |
| Continuation and restoration retain the effective selection; mutable defaults and caller overrides cannot replace it | `Stateagent.Agent.NativeDiscoveryTransportTest` first/continued/restored exact model test; `Stateagent.Agent.SelectionPersistenceTest` default/override restoration and pinned-Claude tests; adapter continuation tests for Claude, Codex, and OpenCode |
| Restoration uses the first completed `selection.resolved`; incomplete or rejected later attempts are ignored; historical `session.started.selections` remains compatible | `Stateagent.SelectionsTest`: first-resolution and legacy compatibility tests; `Stateagent.Runner.SelectionPolicyTest`: schema-v1/v2 restoration compatibility tests |
| Codex normalized command/MCP/web-search events and legacy wire-only logs produce equivalent transcript tool records | `Stateagent.Runner.CodexTest`: normalization, failure, and legacy-fold tests; `StateagentWeb.Observatory.SessionLiveTest`: normalized and legacy Codex rendering tests |

## Exact adapter translations

| Runner | Model boundary | Permission boundary | Stubbed verification |
| --- | --- | --- | --- |
| Native | Exact selected provider model becomes the OpenAI-compatible request `model` on first, continued, and restored turns | The validated native mode retains the harness-owned `on_permission` gate; a missing gate fails before API work | `Stateagent.Agent.NativeDiscoveryTransportTest`; `Stateagent.Agent.LoopTest` and `Stateagent.Agent.SessionTest` permission cases |
| Claude Code | Exact selected value becomes `--model VALUE` on first and `--resume` commands | Exact selected value becomes independent `--permission-mode VALUE` | `Stateagent.Runner.ClaudeTest`: documented command, continuation, conflicts, and raw-argument rejection tests |
| Codex | Exact selected value becomes `exec --json --model VALUE`, including `resume THREAD` | Guarded modes become exact `--sandbox` and `approval_policy` arguments; unrestricted mode becomes the dedicated bypass flag | `Stateagent.Runner.CodexTest`: first/resume argument tests and unrestricted mapping test |
| OpenCode | Exact provider and model ids become `{providerID, id}` in the create request and `{providerID, modelID}` in the prompt request | Only the instance-owned provider-managed mode is accepted; competing ambient permission fields fail closed | `Stateagent.Runner.OpenCodeTest`: create/continue request tests and selection-conflict tests |

Claude and Codex reject every non-empty raw CLI argument list when a policy is
bound. OpenCode rejects competing request-body carriers, and Native rejects a
legacy model or missing harness permission gate. These checks happen before the
stubbed process or HTTP boundary is invoked, preventing ambient configuration
from silently changing the selected model or broadening authorization.

Selection restoration is distinct from reconstructing an external runner's
opaque conversation handle. This matrix proves that the saved runner, public
IDs, sources, and semantic fingerprint are restored fail closed. Native also
proves conversation resurrection end to end. Claude, Codex, and OpenCode prove
exact continuation mappings at their adapter boundaries; persisting those
provider-specific handles across a dead Session requires a separate runner
state restoration contract.
