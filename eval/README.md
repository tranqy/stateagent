# Evaluation probe: compiled projection vs full conversation

Measures whether the shipped `summary_working_memory` context strategy
(`ContextStrategy` / `ContextProjection` / `ContextCompiler`)
preserves response quality at acceptable cost against the
`full_conversation` baseline. Scope, fixtures, and gate criteria were
fixed **before** any measurement.

## Layout

- `lib/stateagent/eval/fixtures.ex` — 3 scripted 4-turn fixtures
  (constraint retention, correction/supersession, stale oversized context
  with a buried fact) + judge rubrics.
- `lib/stateagent/eval/harness.ex` — runs fixture sessions live through
  `Stateagent.Agent` (deterministic `sess-eval-plan150-*` session ids),
  plus the injected-failure demo (G5).
- `lib/stateagent/eval/metrics.ex` — pure metric extraction from the
  event spine: per-turn tokens/latency, wire-input shape, tool-pair
  integrity, integrator tokens, projection traceability, replay
  consistency (restore-boundary simulation).
- `lib/stateagent/eval/judge.ex` — pairwise LLM judge, position-randomized.
- `lib/stateagent/eval/report.ex` — gate evaluation + artifacts.
- `lib/mix/tasks/eval_probe.ex` — `mix eval_probe` entry point.
- `results/plan150-final/` — the committed run: `report.md`,
  `aggregate.json`, `run.json`, per-session metric JSONs, judge JSONs
  with verbatim judge I/O. The session events themselves live in the
  dev database, `stateagent_dev.db` (not committed; session ids referenced
  throughout).

## Running

    source ~/.zshrc                     # FIREWORKS_API_KEY
    mix eval_probe --reps 3             # full run (live LLM, ~30 min)
    mix eval_probe --judge-only ...     # re-judge + re-report from the event
                                        # log: no sessions, nothing deleted
                                        # (the judge still calls the LLM)
    mix eval_probe --no-judge --no-failure-demo  # metrics only

Runs in `:dev` against the checkout's own dev database. Session ids are fixed,
so a full run first deletes the events of the previous run's
`sess-eval-plan150-*` sessions; no other session is written or deleted. The
committed tests stub the provider and never touch the network.

## Headline findings (2026-09-13 run, kimi-k3, 18 sessions)

1. **Quality parity holds.** G1/G2 pass: judged rubric means 9.8 vs 9.8
   (0–10), summary wins+ties 6/9 pairwise, worst criterion deficit −0.22.
   Constraint retention, correction/supersession, and the buried-fact
   recall all survived compilation.
2. **Cost at current integrator verbosity is NOT acceptable on short
   sessions.** G6 fails: summary mode used ~2.1× MORE input tokens per
   turn (turns 2+) across all fixtures — even the oversized-log fixture —
   because the projection is a 7–11 KB pretty-printed JSON re-narration,
   and the integrator re-reads every source event's full payload
   (including `llm.request` raws): 254k integrator input tokens across
   9 summary sessions (4.6× the full arm's 55k total agent input).
3. **Latency is fine.** Summary turn latency ratio 0.9× vs full.
4. **Failure semantics and replay consistency are solid.** Injected
   turn-2 integration failure: turn completed, previous projection
   retained, turn-3 integration recovered. 27/27 restore-boundary
   assemblies reproduced the live wire input exactly.
5. **Incidental production finding:** `Tools.definitions/0` uses
   `function_exported?/2`, so a cold VM advertises a smaller tool list on
   turn 1 than on later turns (delegation sub-tools load mid-session).
   Harness warms up to keep arms fair; the underlying behavior is
   ticket-worthy.

Per the pre-registered promotion rule (G1–G5 pass ⇒ promote regardless of
G6, cost shortfalls recorded honestly): **recommend promotion of the
summary strategy with the cost caveat**, and follow-up work on projection size/integrator
source selection before any default-strategy change.
