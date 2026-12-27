# Summary + working memory context strategy

## Scope

The native runner gains an optional `summary_working_memory` context strategy. `full_conversation` remains the default and keeps the existing runner state and continuation path unchanged. External runners reject the new strategy before launch. The append-only event log remains the complete session record in both modes.

## Events and payloads

- `session.started.context_strategy`: durable selection for every session, including the default without adding a new full-history lifecycle boundary.
- `session.started.context_recent_turns`: durable recent-turn retention limit so restart and live continuation assemble the same working context.
- `context.strategy.selected`: harness-owned explicit selection/restoration activity for summary mode, with `strategy`, `runner_id`, and `restored`.
- `context.strategy.rejected`: harness-owned rejected selection with the requested strategy and reason.
- `context.integration.started`: compiler version, prior projection version/cursor, target turn, and source event IDs.
- `context.integration.request`: the exact provider request body plus compiler/source metadata.
- `context.integration.response`: the exact provider response body plus compiler/source metadata.
- `context.integration.completed`: one complete, validated projection, its source event IDs, and `truncations` (one record per field cap that changed the integrator's output; empty when none did). This single append is the atomic persistence boundary.
- `context.integration.failed`: stage and inspectable reason. It never mutates or invalidates an earlier completion.

Compiler events use normal event provenance, causation, and turn correlation. Raw compiler provider evidence is stored in the request/response events; it is not hidden in logs or a side table.
Compiler response usage remains inspectable in that raw evidence but is excluded from the primary agent-turn token totals, which continue to count only `llm.response` events.

## Projection schema and persistence

`Stateagent.Agent.ContextProjection` is a typed, versioned struct with:

- conversational summary
- objective and success criteria
- constraints
- active and superseded decisions
- known facts with confidence and source event IDs
- active, completed, and blocked delegated work
- open questions
- next actions
- relevant outcome/artifact references
- projection version and source-event cursor

It also has an optional `sections` area: an ordered list of `{"name", "entries"}` sections, each entry `{"text", "source_event_ids"}`, for session-specific structure that fits no fixed field (for example "API endpoints found" or "test failures"). The integrator creates, renames, merges and retires sections as it revises the projection, and must not repeat what a fixed field already holds. Names are unique (case-insensitive). It is a list rather than a JSON object so that the section cap, like the other list caps, keeps the most important sections first. Projections recorded before sections existed restore with `sections: []`.

Consequential entries carry `source_event_ids`. The integrator reads only the events after the previous projection's cursor, excluding `llm.request` (its payload repeats the previous wire input; `message.user`, `llm.response` and `tool.result` carry the turn's new content), so integration input grows with the turn, not the session. It is asked to revise rather than append: merge duplicates, retire stale or trivial facts, and order lists most important first. `ContextProjection.cap/1` then enforces byte and length caps in code (summary, objective, per-entry text, list lengths, and for `sections` the section count, entries per section and name bytes), keeping the head of each list and never truncating `source_event_ids`.

The compiler validates decoded model output before `context.integration.completed` is appended. The projection is persisted only in that append-only event payload; there is no mutable projection row and no event-log truncation.

## Context assembly boundary

`Stateagent.Runner.Native` owns context compilation because it owns the OpenAI message dialect. After a successful native turn it integrates durable events through that turn's `turn.completed` event. On the next turn it creates a fresh input from:

1. the exact stable system instruction resolved on turn one (including an explicit override, or no system message when disabled),
2. a generated assistant-role, non-instructional reference-data message containing the typed projection as compact JSON,
3. a turn-, byte-, and estimated-token-bounded buffer of complete verbatim recent turns,
4. the new user message.

The projection is explicitly labeled untrusted, non-instructional reference data and is never promoted to system or user authority. The native loop then owns the whole in-turn message sequence as before. Context is rebound only before a new user turn; assistant tool-call messages and all matching tool results remain together through every LLM/tool round. Oversized turns are omitted as complete units rather than splitting assistant tool calls from their results. Full-conversation mode continues to pass its existing message list unchanged.

## Failure semantics

Integration starts only after `turn.completed`. Any transport, model, decode, or validation failure appends `context.integration.failed`, returns the successfully completed turn to the idle session, and retains the previous valid projection. With no prior valid projection, the runner uses an empty version-zero projection plus the recent verbatim buffer. Durable turn and provider events are unaffected and remain replayable.

## Restoration

Restoration folds the event log to recover:

- the last durable context strategy selection (legacy sessions default to full conversation),
- the last valid `context.integration.completed` projection (later failures are ignored),
- the original stable system message from the first native request,
- a bounded set of complete recent turns reconstructed from turn-scoped request/response evidence.

This produces the same next-turn compiled input as the live state. Full-conversation restoration retains the existing `Events.Sessions.rebuild_messages/1` behavior.

## Prompt overrides and selection persistence

Context strategy is independent from runner/model/permission selection but is recorded on the same session event spine and restored rather than re-read from caller options. The recent-turn limit is durable policy too; resume-time overrides are ignored. The original native system prompt is resolved exactly once. Summary mode preserves that exact message across compiled turns; it does not re-run prompt resolution. An explicit `system: false` remains systemless; the generated context projection is non-authoritative assistant-role reference data.

## Mid-turn integration

Every `context.integration.*` payload carries `trigger`: `turn_end` for the integration after `turn.completed` (the behavior above), or a mid-turn trigger (`threshold`, `judge`, `checkpoint`) for an integration at a round boundary inside a running turn. Mid-turn payloads also carry `round`, the round about to run, and `context.integration.started` carries `trigger_detail` (for `threshold`: `model`, `context_window`, `threshold`, `fraction_tokens`, `max_tokens`, `limit`, `threshold_tokens`, `estimated_tokens`; for `checkpoint`: `tool_use_id`, `completed`, `checkpoint`, `max_checkpoints`; for `judge`: `model`, `probability`, `threshold`, `judge_event_id`, `latency_ms`; see Settings). Events recorded before this change have no `trigger`; readers treat a missing one as `turn_end`.

The path:

- `Stateagent.Agent.Loop` calls an optional `:round_boundary` hook after each round's tool results, before the next request. The hook may replace the message list; a replaced list is recorded in full on the next `llm.request` (no `history_truncated`), and that request is caused by the integration's `context.integration.completed`.
- `Stateagent.Runner.Native.MidTurnIntegration` is that hook in summary mode. Its trigger policies decide whether to integrate; the `threshold` policy fires when the estimated outgoing request (messages plus tool definitions, about four JSON bytes per token) reaches the smaller of a fraction of the model's context window and an absolute token cap. It then calls `ContextCompiler.integrate_mid_turn/5` on the events up to the round's last `tool.result`, which becomes the projection's cursor, and continues the turn from the system message, the new projection, the turn's user message, and the last round (its assistant tool-call message together with all of its results). Recent raw turns and earlier rounds are dropped from the wire input because the projection covers them; the event log still has them.
- The `checkpoint` policy fires when the round that just finished called the native `checkpoint` tool, which the model calls alone right after it finishes a sub-task. The tool only acknowledges (`Checkpoint noted.`); the hook reads the call off the message list, so the checkpoint round's `tool.result` becomes the cursor and the checkpoint round is the raw round the turn continues from. Policies run in order (`threshold`, then `checkpoint`) and the first that fires names the trigger. The tool is offered only where a call integrates: the native runner passes the loop `:exclude_tools` with `checkpoint` in it unless the strategy is `summary_working_memory` and the checkpoint trigger is enabled. An excluded tool is left out of each request's `tools` list, of the default system prompt's tool guidance, and of the threshold's request estimate, and a call to it is refused as an unknown tool.
- The `judge` policy (off by default) asks a decision model (Kev or Jev, over the `POST /v1/systemone` API; `Stateagent.LLM.SystemOne`, `Stateagent.Runner.Native.SeamJudge`) one `noul` question at each round boundary: did the last round finish a sub-task? The state is the objective (the projection's, else the turn's user message) plus the last round's assistant message, tool calls and tool results, capped at `max_state_bytes` (12,000 by default, inside Kev's validated 8K-token context). P(yes) at or above `threshold` integrates with trigger `judge`. Every call appends `context.integration.judge` (runner-owned; excluded from integrator input and from `session_history` by default), caused by the round's last `tool.result`, with `trigger`, `turn`, `round`, `model`, `threshold`, `probability`, `decision` (`integrate`, `skip` or `failed`), `latency_ms`, `error`, `state_bytes` and `raw` (`request` and `response`). A failure, timeout, crash or malformed answer is a `failed` no, which leaves only the threshold; after two failures in a turn the judge is not asked again until the next turn. Policies run in order (`threshold`, `checkpoint`, `judge`), so the judge is asked only when neither cheaper trigger fired.
- A policy runs only if compacting would shrink the request, so a turn whose single remaining round is still over the threshold does not integrate every round. A failed mid-turn integration appends `context.integration.failed`, leaves the messages unchanged and continues the turn; after two failures in one turn it stops trying until the turn ends.
- The turn-end integration builds on the newest mid-turn projection, so it reads only the events after the mid-turn cursor. The completed turn kept in the recent-turn buffer is the user message plus what followed the last compaction, and restoration rebuilds the same turn from the last request.

Settings (not recorded on the session; each threshold integration records the values it used in `trigger_detail`):

- Context window: the `:context_window` session option, else `config :stateagent, :context_windows, %{"model-id" => tokens}`, else `config :stateagent, :default_context_window`, else a conservative 32,768 tokens (`Stateagent.LLM.ContextWindow`). `config/config.exs` sets the default model, Fireworks kimi-k3, to its served 1,048,576-token window.
- Threshold: the `:context_integration_threshold` option, else `config :stateagent, :context_integration_threshold`, else 0.6. `false` or `nil` disables the fraction limit.
- Absolute cap: the `:context_integration_max_tokens` option, else `config :stateagent, :context_integration_max_tokens`, else 128,000 tokens. `false` or `nil` disables the cap, leaving the fraction alone. The fraction keeps a request inside the window; the cap limits cost on large windows (0.6 of kimi-k3's 1,048,576 tokens is about 629K tokens per request).
- The trigger fires at `min(fraction x window, max_tokens)` over the enabled limits; disabling both disables the backstop. `trigger_detail` records `threshold` (the fraction), `fraction_tokens` (fraction x window), `max_tokens`, `threshold_tokens` (the limit that applied), and `limit`: `"fraction"` or `"max_tokens"`, whichever was lower (`"fraction"` on a tie). A disabled limit is recorded as `null`. The trigger stays `threshold`.
- Checkpoints per turn: the `:context_integration_max_checkpoints` option, else `config :stateagent, :context_integration_max_checkpoints`, else 3. Each checkpoint integration attempt counts, failed ones included; once the turn has used its quota, further checkpoint calls are acknowledged but ignored until the next turn. `false`, `nil` or `0` disables the trigger. `trigger_detail` records the call's `tool_use_id`, its `completed` note (trimmed, at most 500 bytes, or `null`), the 1-based `checkpoint` number in the turn, and `max_checkpoints`.
- Seam judge: the session's `:seam_judge` keyword option merged key by key over `config :stateagent, :seam_judge` (`seam_judge: false` turns it off for one session). Keys: `enabled` (default `false`), `base_url` (server root; `/v1/systemone` is appended; required unless `client` is set), `model` (default `"kev-latest"`), `api_key` (bearer token; `SEAM_JUDGE_API_KEY` at boot), `threshold` (default 0.8; decision models are overconfident, so set it on held-out data), `timeout_ms` (default 2,000), `max_state_bytes` (default 12,000), and `client` (a 2-arity fake for tests). The judge is off unless `enabled` is `true` and a `base_url` or `client` is set. Tests set a `Req.Test` plug in config, so no test reaches a real server.
