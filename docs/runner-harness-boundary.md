# Runner and harness boundary

Stateagent's runner decides and performs an agent turn. The harness governs
that work and makes it observable.

| Responsibility | Runner | Harness |
| --- | --- | --- |
| Model reasoning and provider dialect | owns | — |
| Tool-call interpretation and continuation history | owns | — |
| Turn, LLM, tool, and runner error events | emits | persists and presents |
| Session process, supervision, and idle lifecycle | — | owns |
| Approval registration, timeout, and operator decision | requests | owns |
| Cancellation and OS-process policy | cooperates | owns |
| Workspace selection, durable identity, and lifecycle events | consumes exact resolved workspace | owns |
| Event persistence, replay, and UI | — | owns |

`Stateagent.Agent.Session` calls only the turn callbacks in `Stateagent.Runner`:
`first_turn/2`, `continue_turn/3`, and `recoverable?/1`. Capability consumers
may call `capabilities/1`, which returns provider-neutral model and permission
metadata without exposing provider CLI/HTTP dialects. Turn callbacks return
opaque continuation state. The harness stores and returns it unchanged; only
the runner may interpret it or append a user message. The native OpenAI-compatible implementation lives behind
`Stateagent.Runner.Native`; external runtimes should implement the same
contract without leaking their provider protocol into the session.

At native parent admission, `Delegation.CapabilitySnapshot` calls the configured
runner catalog once per runner and freezes a public delegation projection for
the session. It retains explicit available/stale/unknown/unavailable states,
runner-scoped public model IDs, source provenance, and a deterministic
fingerprint in `session.started`; it never serializes `Source.raw` or opaque
provider values. The loop and recursive children receive that exact snapshot,
and restored sessions rebuild it from the recorded evidence rather than
silently consulting mutable discovery. Observatory policy preview uses the same
resolver, so it does not manufacture always-available candidates independently
of dispatch.

Every turn also receives the same validated `SelectionPolicy` under
`:selections`. The harness persists only public IDs, sources, and a non-secret
semantic fingerprint. At the owning adapter boundary, the runner recovers the
exact opaque model and permission values and translates them to its API, CLI,
or HTTP dialect. This happens before provider work starts on first,
continuation, and restored turns. Legacy model options may not contradict the
policy. Claude and Codex reject every non-empty raw CLI argument list while a
policy is bound because workspace and config carriers can change model,
provider, or permission behavior indirectly. Rejection happens before provider
I/O and reports only the runner identity, never the opaque argument value.
Low-level command builders retain raw arguments for legacy direct integrations
that do not bind a selection policy; the public runner path always binds one.

Selection itself is a harness-owned event sequence. A launch or restoration
emits `selection.requested`, the provider-neutral snapshot and redacted raw
discovery evidence as `selection.capabilities`, one `selection.validated` per
model/permission choice, user acknowledgement as `selection.confirmation`, and
only then `selection.resolved`. A failed preview, validation, confirmation, or
restoration ends in `selection.rejected` before workspace materialization or
provider work. These events share a correlation id and their persisted global
ids are the authoritative order. `Stateagent.Selections.fold/1` restores the
first completed resolution; it ignores incomplete/rejected attempts and falls
back to `session.started.selections` for historical logs.

Capability `Source.raw` is evidence, not an invocation escape hatch. It is
persisted under operator visibility only after recursive redaction of keys that
can carry credentials. Exact opaque model and permission invocation values
remain adapter-private; the event records a redacted marker and their
non-secret semantic fingerprint instead. Provider request/response wire data
continues to use the existing runner-owned `llm.*`/`runner.raw` events.

Cancellation crosses the boundary through `Stateagent.Cancel`: a runner and
the tools it launches must register cancellable OS-process handles under the
session id. The harness owns cancellation policy and drives `stop_session/1`
and bounded reaping before terminating the runner task. A runner must not
implement a competing session-level cancellation policy.

The normalized event ownership lists in `Stateagent.Runner` are disjoint by
contract. In particular, runners do not emit `session.started`,
`session.ended`, `workspace.resolved`, `workspace.failed`, `message.user`, or
`permission.check`; those describe harness lifecycle or policy decisions rather
than agent reasoning. The Observatory also derives workspace presentation only
from normalized events. Neither a runner nor the UI may create a competing
workspace identity.

The harness resolves a canonical workspace before starting a Session and emits
exactly one `workspace.resolved` or `workspace.failed` outcome for that attempt.
On success, `session.started` is caused by the resolution event. The resulting
`Workspace` struct is passed unchanged on first, continued, and restored turns.
Restoration folds the event log and revalidates the recorded filesystem identity;
caller options cannot relocate an existing session. Temporary directories are
retained until a separate retention policy is explicitly designed.

## Verification map

The cross-layer acceptance matrix in
[`model-permission-selection-acceptance.md`](model-permission-selection-acceptance.md)
maps selection precedence, event order, rejection boundaries, redaction,
adapter translations, continuation, and restoration compatibility to stubbed
automated tests. No acceptance test invokes a live provider, CLI, or server.

Selection restoration and conversation-state restoration are separate
contracts. The durable selection fold restores the runner identity, public
IDs, sources, and semantic fingerprint. Native can also rebuild its message
history from `llm.*` events. External runner handles remain opaque to the
harness, so persisting and rebuilding a Claude session id, Codex thread id, or
OpenCode session id across process death requires its own runner-state
restoration seam; adapter continuation tests exercise those handles without
claiming that Session currently reconstructs them.

## Delegated child-run boundary

Delegation composes the same boundary; it does not create a second provider
invocation path. `Stateagent.Tools.Delegation` is an approval-gated native tool:
it validates the request and budget, asks `Stateagent.Delegation.Router` to
evaluate capability profiles and effective preferences, and emits the normalized
delegation sequence through `Stateagent.Events`. It never calls an adapter
directly.

`Stateagent.Delegation.Lifecycle` is the harness-side owner of a selected
child. It resolves the selected harness through the runner catalog, starts a
regular `Stateagent.Agent` child session, and observes
child `turn.completed` or `error` events. Its public handle is a stable
delegation id plus child session id, never an adapter pid, CLI process, or
provider conversation handle. Cancellation goes through `Agent.cancel/1` and
is recorded as `delegation.cancelled`; completion, failure, and bounded results
are likewise recorded only through the event spine.

Lifecycle also serializes one total-tree budget ledger. Before any
`delegation.requested`, candidate-routing, or launch event, the tool reserves
exactly one unit against an immutable tree id, maximum depth, and maximum
budget. The subsequent request event is the durable consumption record; only
failure to persist that request releases the provisional reservation. No unit
is released for no-candidate routing, ask-first waiting/rejection, launch
failure, cancellation, or completion, because each represents an admitted
dispatch attempt. On the next reservation, the append-only request ledger is
reconciled before the atomic check, so process restart cannot reset consumed
units and concurrent siblings cannot both claim the final unit.

Children receive the same tree id and maxima, depth incremented by one, and
the launching delegation as `parent_delegation_id`. Lifecycle verifies that
lineage against the owned reservation, so a nested caller cannot lower depth,
change trees, or increase either maximum. Only immutable capability profiles
and public model catalogs needed for another dispatch cross this seam; routing
approval is not converted into a child permission mode, and the child's normal
runner selection and runtime permission checks still apply.

For a Project parent, lifecycle passes only the persisted project id through
the ordinary workspace resolver; the child receives the same canonical Project
identity after the resolver reloads and revalidates it. A temporary parent does
not lend its session-owned directory to a child. The child receives its own
canonical repository-local `.tmp/<child-session-id>` directory, so concurrent
children cannot collide with the parent or one another. That isolated child
directory is reusable only through the child's own event-verified restoration
history and is retained under the existing workspace-retention policy.

The parent-side `delegation.launched` event records a normalized
`workspace_lineage` payload (schema version, delegation id, relationship, and
public parent/child workspace identities). `same_project` means both sessions
resolve the same Project id and canonical path; `isolated_child` means a
temporary child owns a distinct session-derived path. The child session's own
`workspace.resolved` event remains authoritative for restoration; the lineage
payload explains the relationship without a side table or UI inference. Paths
are non-secret operator-visible workspace identity under the existing event
contract. Neither relationship is a filesystem sandbox, and no delegation
approval broadens the child's runner permission mode.

Preference precedence is `dispatch > session > project > global`, with the
most restrictive routing mode winning (`manual_only`, then `ask_first`, then
`automatic`). Disallowances accumulate across every scope and cannot be
overridden by force, preference, or a narrower scope. The router consumes public
capability snapshots only: unavailable, unknown, and stale candidates are
non-launchable. It preserves every evaluation and returns exactly one of
`selected`, `ask_first`, or `no_candidate`. Automatic `selected` routes launch
through lifecycle immediately. An `ask_first` route remains pending until an
operator uses the decision command with an exact public harness/model pair from
the recorded eligible evaluations, or rejects it.

For each native dispatch, the tool allocates its stable delegation ID before
policy resolution. `Stateagent.Delegation.Policy.load/5` reads the
durable global and active-Project rows, folds the session's append-only
`delegation.preference` events (including only a dispatch preference whose
scope ID equals that delegation ID), and merges explicit per-call overrides. A
dispatch-scoped event is therefore one-shot: it cannot leak into the next
delegation in the session, while replay with the same ID restores it. The loader
returns one immutable effective map plus source scope IDs, event IDs where
applicable, per-source fingerprints, and a deterministic effective-policy
fingerprint. The delegation tool passes that snapshot directly to
`Router.select_effective/4`; both `delegation.requested` and
`delegation.selected` record the same provenance envelope. Invalid persisted or
replayed policy stops routing before a request event is emitted.

| Owner | Events / responsibility |
| --- | --- |
| Delegation tool + router | `delegation.requested`, `delegation.candidate_evaluated`, `delegation.selected` |
| Operator/policy boundary | `delegation.preference`, `delegation.user_decided` |
| Lifecycle harness | `delegation.acknowledgement_required`, `delegation.launched`, `delegation.progressed`, `delegation.continued`, `delegation.cancelled`, `delegation.failed`, `delegation.completed` |
| Child runner | its ordinary turn/LLM/tool events only |

`Stateagent.Delegation.Events.fold/1` restores the tree and terminal state from
that append-only sequence, including the latest event identity and original
correlation needed to continue the causal chain after a page reload.
`Lifecycle.decide/5` serializes competing decisions, accepts only an undecided
ask-first node, and validates the exact recorded candidate without refreshing
or broadening policy. Approval emits `delegation.user_decided` and launches
only through lifecycle; rejection emits the decision followed by
`delegation.cancelled`. A second, stale, malformed, or excluded choice fails
closed. The dispatch tool's permission gate authorizes creating the pending
delegation; it is separate from this explicit operator decision and from any
permissions the child later requests at runtime.

The child prompt carries the recorded objective, context, constraints, and
expected output as separate sections, rebuilt from `delegation.requested`.

### Permission acknowledgement for a child

A permission mode that needs an acknowledgement needs one for a delegated child
too. The admission check refuses the first start and returns the exact context
it computed: runner, permission mode, semantic fingerprint, and workspace.
Lifecycle records that context in `delegation.acknowledgement_required`, and the
node waits as `awaiting_acknowledgement`. The parent model is told the child has
not started, and has no tool that can approve it.

`Lifecycle.acknowledge/6` accepts the event ID the operator was shown and the
server-verified operator identity, and refuses a missing identity, a replaced
request, or a request that is already decided. It records
`delegation.user_decided` with `kind: "permission_acknowledgement"`, which the
fold keeps apart from an ask-first harness choice, then launches with the
recorded context. If any part of the context has changed, nothing starts and a
new request is recorded.

Waiting has no time limit and survives a restart. The delegation keeps the one
budget unit it reserved at dispatch: approval costs no second unit, and
rejection or cancellation does not return it.

### Child outcome and cancellation

A child's `error` event does not by itself fail the delegation, because runners
recover from many errors. `turn.completed` completes it. An error a runner
cannot recover from stops the child session, so a trailing error becomes the
failure once that session has stopped. Live observation and restoration share
this rule (`Restore.latest_child_outcome/2`).

`Lifecycle.cancel/3` records `delegation.cancelled` only after the child has
confirmed that it stopped, or when no child was started. A cancellation during a
launch takes effect when the child appears. A child that finished before the
cancellation took effect is recorded as completed, with its result. The event's
provenance names who asked: the parent model or the signed-in operator. An
unconfirmed stop returns `{:error, {:cancel_unconfirmed, reason}}` and leaves
the node running.

### Live delegated-child restoration

`Lifecycle.restore/1` folds the parent delegation events, but treats the
parent-side lineage as explanation rather than filesystem authority. For every
non-terminal `delegation.launched`, it takes the exact child `session_id`,
subscribes to the child topic, looks up the already-registered Session process,
monitors that exact pid, and then folds the child log, which closes the
replay/subscription race. A live child is reattached even if its workspace has
since moved, so it can still be stopped. For a stopped child with no recorded
outcome, the workspace is revalidated against the recorded lineage only to
report the reason for the failure. Restoration never calls `start_session/2` or
`resume_session/2`, never allocates a replacement workspace, and never reserves,
refunds, or consumes a delegation-budget unit.

The resulting state machine is:

| Durable parent state | Child evidence | Restore action |
| --- | --- | --- |
| terminal | any | restore the terminal public projection only |
| running | registered Session pid | subscribe, monitor, and reattach |
| running | terminal child event won the race | emit the corresponding parent terminal transition once |
| running | missing/dead Session and no terminal child event | emit attributed `delegation.failed` with `retry: explicit_new_delegation_required` |

Nothing in the app calls `Lifecycle.restore/1` after a restart, so a child that
was unfinished still shows as running. Use Cancel to clear it.

The lifecycle emits `delegation.progressed` only for an observed child lifecycle
event (`turn.started` or `message.user`). `Lifecycle.continue/3` first asks the
existing Session to accept the message through its normal selection and
permission boundaries and emits `delegation.continued` only after that action
succeeds. Both transitions retain the delegation correlation and are caused by
the latest parent delegation event; the corresponding child event identity is
recorded in the payload rather than substituted as parent causation. A monitored
process loss is reconciled against both logs before failure is emitted, so a
completion/error/cancellation race cannot create a second terminal transition.

`Lifecycle.restore/1` may also rebuild terminal public
handles, but never retries or duplicates a child launch. A live configured
parent-to-child exercise remains an operator-authorized checkpoint; the
automated matrix uses fixtures and stubs exclusively.
