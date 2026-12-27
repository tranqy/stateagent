# Cross-harness delegation acceptance

This is the durable verification map for cross-harness delegation. The delegated-run tests use
only capability fixtures, a test runner, and event-spine assertions. They never
start Claude Code, Codex, OpenCode, a live provider, or the Phoenix server.

## Automated matrix

| Acceptance criterion | Automated evidence |
| --- | --- |
| Native parent can dispatch Claude, Codex, and OpenCode selections through the stable tool and lifecycle contracts without adapter invocation | `Stateagent.Delegation.CrossHarnessTest`: “native delegation dispatches each supported external harness through one stub boundary” |
| Automatic routing selects one eligible candidate and records request, every candidate evaluation, selection, launch, and completion through `Stateagent.Events` | The same three-harness test plus `Stateagent.Delegation.EventsTest` |
| `ask_first`, forced, preferred, avoided, and disallowed policy outcomes are deterministic | `Stateagent.Delegation.CrossHarnessTest`: “automatic, ask-first, forced, preferred, avoided, and disallowed routing is deterministic”; `Stateagent.Delegation.RouterTest` |
| A disallowed profile/model cannot be re-authorized by a narrower forced choice | `Stateagent.Delegation.PreferencesTest`: prohibition precedence; cross-harness policy matrix |
| Native dispatch automatically loads durable global/project preferences, restores session policy plus only the matching one-shot dispatch event, and records a replay-stable fingerprint/source list | `Stateagent.Delegation.PolicyTest`, including “a one-shot dispatch preference does not leak into the next dispatch”; `Stateagent.Tools.DelegationTest`: “native dispatch consumes durable policy and records deterministic provenance” |
| A normally launched native parent receives one bounded runner-catalog snapshot; public model IDs remain runner-owned, non-available runners/models are excluded, recursive children inherit it, and restoration rejects altered evidence | `Stateagent.Delegation.CapabilitySnapshotTest`; `Stateagent.Delegation.RecursiveLimitsTest`; `StateagentWeb.Observatory.DelegationLiveTest` |
| Delegated children inherit the parent's full-text persona snapshot through the durable reservation for both `layer` and `replace`; restart and hard persona deletion cannot change it. Child permission mode remains routing-owned and persona tool allowlists are ignored. Runner behavior follows the [persona injection matrix](persona-prompt-injection.md): Codex `replace` is file-mediated with layer fallback on staging failure, while OpenCode `replace` degrades to `layer`. | `Stateagent.Delegation.PersonaInheritanceTest`; `Stateagent.Runner.Persona` |
| Unavailable, stale, or unknown capability snapshots cannot launch | `Stateagent.Delegation.CrossHarnessTest`: availability exclusion matrix; `Stateagent.Delegation.RouterTest` |
| Invalid explicit model selection fails before intent is recorded; automatic default/model fallback remains deterministic | `Stateagent.Delegation.CrossHarnessTest`: “hard prohibitions beat narrower force and invalid explicit models fail closed”; `Stateagent.Delegation.RouterTest`: allowed fallback cases |
| Recursive depth and a serialized total-tree budget block dispatch before request, routing, or child start | `Stateagent.Delegation.RecursiveLimitsTest`: inherited depth/lineage, nested boundary, last-unit sibling race, terminal consumption, and restart restoration; `Stateagent.Tools.DelegationTest`; `Stateagent.Delegation.CrossHarnessTest` |
| Launch, cancellation, child failure, concurrent children, bounded result collection, and event-log restoration preserve attribution | `Stateagent.Delegation.CrossHarnessTest`; `Stateagent.Delegation.LiveChildRestoreTest`: Lifecycle crash during a live turn, duplicate restore, terminal race, continued completion/failure/cancellation, missing child, workspace validation, and unchanged budget/request accounting; `Stateagent.Delegation.EventsTest` |
| No tested route bypasses the event spine, resolved Project workspace, or normal tool permission classification | Three-harness cross-layer test asserts exact child workspace and event-folded results; `Stateagent.Tools.DelegationTest` asserts approval; `Stateagent.Agent.SessionTest` covers the permission gate |
| Project and temporary child workspace identity is deterministic, explainable, retained, and exactly restorable | `Stateagent.Delegation.WorkspaceInheritanceTest`: same-Project resolution, isolated temporary lineage, concurrent distinct paths, canonical containment, retained directories, child event-fold restoration, and parent lifecycle restoration |
| Observatory controls render the same folded policy and tree state | `StateagentWeb.Observatory.DelegationLiveTest`; `StateagentWeb.Observatory.SessionLiveTest` |

## Manual checkpoint (operator authorization required)

The following checks deliberately remain manual or follow-up work rather than
claims made by the stub matrix:

- After a configured external runner is available, an operator must exercise
  one authorized parent-to-child dispatch and confirm raw adapter-wire events,
  live tree updates/cancellation, and reload restoration. This requires a live,
  user-authorized harness.
- Ask-first approval/rejection is automated by
  `Stateagent.Delegation.AskFirstTest` and Observatory SessionLive tests:
  recorded eligible choices launch exactly once through lifecycle, while stale,
  duplicate, malformed, excluded, and concurrent choices fail closed and
  reload from the event fold.
- Live-child continuation and restoration are covered with stub runners. The
  remaining operator checkpoint is to confirm the same normalized transitions,
  raw adapter-wire evidence, cancellation, and reload behavior against an
  authorized real harness; the live check must not weaken child permission or
  selection gates.
- Project children re-resolve the same canonical Project identity. Temporary
  children deliberately receive distinct session-owned repository-local paths;
  this is the durable isolation contract, not an outstanding same-path gap and
  not a filesystem sandbox claim.

These gaps do not authorize a bypass: until each path is implemented, it must
remain unavailable rather than broaden permission, workspace, or routing
policy.
