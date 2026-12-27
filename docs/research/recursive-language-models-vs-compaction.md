# Recursive Language Models vs. our compiled-context compaction

Research date: 2026-11-19. Primary sources for Part 1; this repository, as it was on that date, for Part 2. Claims I could not confirm against a primary source are marked **[unverified]**.

> **What was built since.** The threshold-first recommendation in §3.3 was not followed. The strategy integrates after every turn, reads only new events and caps the projection's size; a request-size threshold covers long turns; and the native `session_history` tool lets the agent get back what was pruned. [Summary + working memory](../summary-working-memory.md) describes the current design. Part 2 and the open questions below describe the code before those changes.

## Summary

- **RLMs** (Zhang, Kraska, Khattab; blog Oct 2025, arXiv 2512.24601 v1–v3) keep the long input *out* of the root model's window. They put it in a Python REPL as a variable. The root model writes code to peek at, grep and chunk it, and calls sub-LMs from inside that code. Only small metadata about each REPL output goes back into its history.
- **Reported gains** come on dense long-input tasks (OOLONG, OOLONG-Pairs, BrowseComp-Plus at 6–11M tokens, CodeQA). The headline is GPT-5 RLM at 91.3 on BrowseComp+ (1K docs), against 70.5 for a compaction/summary agent and 0.0 for the base model, at about $1 per query. Costs are heavy-tailed, all calls are sequential, and runtimes run from seconds to minutes.
- **Independent checks are mixed.** A reproduction found that depth 1 helps on hard tasks, while depth 2 or simple retrieval hurts and inflates time (3.6s to 344.5s). A NeurIPS 2026 workshop audit found that matched-budget simpler routes (retrieval, deterministic operators) usually match or beat RLM at 5.8–15.9x lower cost.
- **The papers do not evaluate multi-turn agent sessions.** Their target is a single long prompt. Applying RLM to "my own session history" is an extrapolation (Prime Intellect's "context folding" framing, and the Prime Agent harness from Aug 2026).
- **Our summary strategy** (`summary_working_memory`, native only, opt-in) rebuilds the window each user turn from four parts: the system message, a typed projection, the last 2 verbatim turns and the new user message. A separate integrator LLM writes the projection after every turn. Our evaluation found quality parity (9.8 vs 9.8) but about 2.1x *more* input tokens, and the integrator cost 4.6x the full arm's total input.
- **Two gaps matter most for compaction.**
  1. Nothing bounds context *within* a long multi-round turn. Rebinding happens only between user turns.
  2. Once the projection omits a detail, the agent has no way to recover it. The spine holds every raw payload, but the agent cannot query it.
- **Recommendation: a hybrid.** Keep a compiled working state, but make compaction *threshold-triggered*, not every turn. Fix the integrator's source bloat. Add a bounded, read-only **"session history" tool** so the agent can search and read its own event spine, which is RLM's "context as environment" idea minus the arbitrary-code REPL. Treat programmatic sub-LM recursion over slices as a later, measured experiment, not v1.
- **The history tool is the only piece that can also reach the claude, codex and opencode runners**, as a CLI or MCP tool. Window management stays native-only.

---

## Part 1 — Recursive Language Models (primary sources)

### 1.1 Timeline of first-party sources

| Date | Source | Notes |
|---|---|---|
| 2025-10-15 | Blog: Zhang & Khattab, "Recursive Language Models" [B] | Initial experiments, GPT-5 / GPT-5-mini, OOLONG + BrowseComp-Plus (20 queries) + LoCoDiff anecdote |
| 2025-12-31 | arXiv 2512.24601v1 (Zhang, Kraska, Khattab) [P1] | Full paper; four tasks; Qwen3-8B post-training |
| 2026-01-28 | arXiv v2 [P2] | Table 1 with CodeAct, Summary agent, no-sub-call ablation; cost mean ± std |
| 2026-01-01 | Prime Intellect blog "RLM" (Müller) [PI] | Third-party but collaborating; RLMEnv; "context folding" framing for long-horizon agents |
| 2026-05-11 | arXiv v3 [P3] | Adds depth=3 rows, a Claude Code baseline, renames the baseline "Compaction agent", adds LongCoT-mini and MRCRv2 (RL-trained Qwen3-4B) |
| 2026-08-24 | Prime Agent, arXiv 2608.23552 (Karten, Zhang, Müller, …) [PA] | Long-horizon harness built on a persistent RLM-style IPython REPL plus a cross-trajectory "Continual Harness" |
| ongoing | `alexzhang13/rlm` library (`pip install rlms`) [G]; `dspy.RLM` [D] | Reference implementation; DSPy module that replaces CodeAct/ProgramOfThought (deprecated 3.4, removed 3.5) |

The NeurIPS 2026 acceptance of the main paper is stated in the blog header and the GitHub README [B][G]. The arXiv comments field lists no venue [P-abs]. **[unverified against the NeurIPS proceedings]**

### 1.2 Core mechanism

- An RLM has the same interface as an LM call: `rlm.completion(messages)` stands in for `llm.completion(messages)` [B][G]. Formally RLM(q, C) has the same input and output types as an LM [B].
- The prompt P is stored as a variable in a persistent Python REPL. The root model sees only constant-size metadata: the length, a short prefix and how to access the variable [P2 §Algorithm 1].
- The root writes code to peek at, regex-filter, chunk and transform P. It calls `llm_query` (a sub-LM) *programmatically*, for example in a loop over slices. **Only constant-size metadata about stdout is added to the root's history.** Intermediate results live in REPL variables [P2].
- The run ends with `FINAL(answer)` or `FINAL_VAR(var_name)`. Because a final answer can be a variable, output length is not capped by the window [B][P2].
- **Depth.** The blog and v1/v2 use depth 1, meaning sub-calls are plain LMs [B][P2]. v3 adds `rlm_query`, which starts a full nested RLM loop, and tests depths 0–3. At the depth cap, `rlm_query` falls back to `llm_query` [P3, appendix prompt 1c].
- The paper rejects a "similar-looking" scaffold (Algorithm 2) for three reasons [P2]:
  1. The prompt sits in the LM history, so the design falls back to compaction.
  2. A `Finish` action caps output at the window.
  3. Sub-LMs can be invoked only as a few verbalized actions, not over Ω(|P|) or Ω(|P|²) slices from code.

  The authors aim the same critique at CodeAct and at "self-delegation" sub-agent methods: they verbalize sub-calls autoregressively instead of issuing them programmatically [P2].
- **On compaction specifically:** compaction is "rarely expressive enough for tasks that require dense access throughout the prompt," since it "presumes that some details that appear early in the prompt can safely be forgotten" [P2]. The blog also calls RLMs a *generalization* of summarization-based context management, where the model chooses what to summarize and over which subsets [B].

### 1.3 Context rot claim

- The authors use "context rot" for the drop in recall and reasoning as token count grows. They argue that needle-in-a-haystack scores (RULER at 90%+) understate how much models degrade in long chats [B].
- Their stated hypothesis is that long sequences are out of distribution. RLMs *sidestep* the problem rather than fix it, by never putting the whole context into one call [B]. Prime Intellect makes the same framing [PI].
- Their own data supports this only for *information-dense* tasks. On small inputs the base LM beats the RLM, and the RLM overtakes GPT-5 only beyond about 2^14 tokens on their scaling plot [P2, Observation 3].

### 1.4 Benchmarks and numbers

**Blog (Oct 2025) [B].** Absolute values appear only in the figures, so these are as the text states them:
- OOLONG trec_coarse at about 132k tokens: RLM(GPT-5-mini) beats GPT-5 by more than 34 points (about 114%), at roughly the same mean cost per query, with a cheaper median.
- OOLONG at about 263k tokens: RLM(GPT-5-mini) wins by more than 15 points (about 49%).
- BrowseComp-Plus, 20 queries: RLM(GPT-5) is the only method that stays perfect at 1,000 documents. The no-recursion ablation scores about 90%.
- LoCoDiff is anecdotal only.

**Paper v2 Table 1 [P2]** (score, mean cost ± std; * means some runs hit context limits). For the GPT-5 rows, the RLM sub-calls use GPT-5-mini.

| GPT-5 | CodeQA | BrowseComp+ (1K docs, 6–11M tok) | OOLONG (131k) | OOLONG-Pairs (32k, F1) |
|---|---|---|---|---|
| Base | 24.0* ($0.13) | 0.0* | 44.0 ($0.14) | 0.1 ($0.16) |
| CodeAct + BM25 | 22.0* | 51.0 ($0.71±1.20) | 38.0 | 24.7 |
| CodeAct + sub-calls | 24.0* | 0.0* | 40.0 | 28.4 |
| Summary (compaction) agent | 58.0 ($1.31±1.46) | 70.5 ($0.57) | 46.0 ($0.13) | 0.1 |
| **RLM** | **62.0** ($0.11) | **91.3** ($0.99±1.22) | **56.5** ($0.43±0.85) | **58.0** ($0.33) |
| RLM, no sub-calls | 58.0 | 88.0 ($0.44) | 36.0 | 43.9 |

- With Qwen3-Coder-480B as the model, RLM scores 56.0 / 44.7 / 48.0 / 23.1. On CodeQA the *no-sub-call* ablation beats the full RLM, 66.0 vs 56.0 [P2].
- Qwen3-8B RLM scores 26 / 2 / 24 / 4.3. The fine-tuned RLM-Qwen3-8B scores 32 / 14 / 32 / 5.2, a median gain of 28.3%. It was trained on about 1,000 filtered trajectories from Qwen3-Coder, for 300 steps and about 48 H100-hours [P2][P3].

**v3 additions [P3]:**
- GPT-5 RLM at depth 3 scores 58.0 / 92.0 / 58.0 / **76.0**, against 62.0 / 91.3 / 56.0 / 58.0 at depth 1.
- The new baseline, Claude Opus 4.1 running in Claude Code, scores 12.0* / 0.0* / 40.2 ($3.43) / 0.1 ($6.75).
- The abstract claims median gains of 26% over compaction, 130% over CodeAct with sub-calls and 13% over Claude Code "at comparable cost". **[the abstract wording comes via a fetch summary; the per-benchmark rows above were read from the table]**
- LongCoT-mini: GPT-5.2 base scores 38.7; RLM with decomposition hints scores 65.6. **[the setup details were not read]**

### 1.5 Cost and latency

- The median RLM run costs less than the median base-model run, but "many outlier RLM runs are significantly more expensive than any base model query" [P2, Fig. 3]. The std is often at or above the mean (for example $0.99 ± $1.22).
- RLM is up to 3x cheaper than the summary agent, because it reads selectively [P2].
- All LM calls are blocking and sequential. Runtime ranges from seconds to minutes, and there is no prefix caching [B][P2][P3]. Iteration caps exist, but the authors give no strong guarantee on total cost or runtime [B].
- Prime Intellect reports large extra sub-LLM token budgets and a significant wall-clock increase in every environment. Main-model tokens drop on DeepDive and on long OOLONG [PI].

### 1.6 Failure modes and acknowledged limitations

- **Prompt sensitivity.** A prompt written for GPT-5 caused Qwen3-Coder to issue "thousands of LM subcalls for basic tasks" until the authors added one sentence [P2, App. B/C.1].
- **Coding skill.** Models with weak coding skills, such as Qwen3-8B, make poor RLMs [P2].
- **Output budget.** Thinking models run out of output tokens. Qwen3-235B improved only from about 30% to 38% on OOLONG [P2].
- **Brittle answer detection.** Telling a final answer apart from an intermediate thought is brittle, and models sometimes emit plans as answers [P2]. The reproduction saw raw code and debug logs returned as final answers [R1].
- **Counting.** Performance degrades on counting questions at longer lengths [B].
- **Untested ground.** Harder, natural long-context tasks and guardrails are "highly under-explored". Sub-call cost can explode. Training is shown only at small scale [P3 §7].
- **Under-use of sub-LLMs.** Prime Intellect found that models often under-use sub-LLMs, that RLM *hurts* math-python and OOLONG-synth, and that tool outputs reachable only through sub-LLMs plus a 120s REPL timeout constrain it [PI].

### 1.7 Independent replications and critiques

- **Wang, "Think, But Don't Overthink: Reproducing RLMs"** (arXiv 2603.02615, Mar 2026; DeepSeek v3.2 and Kimi K2 on S-NIAH and OOLONG) [R1]:
  - Depth 1 helps on complex tasks.
  - Depth 2, and RLM on simple retrieval, *degrades* accuracy. Base models scored 100% on simple retrieval without the wrapper.
  - Execution time rises sharply, for example from 3.6s to 344.5s.
  - **[exact accuracy table not read]**
- **Kaloidas, "When Are Recursive Language Models Useful? A Cost-Aware, Task-Conditional Evaluation"** (NeurIPS 2026 Long-Context FM workshop poster) [R2]:
  - Under matched information and budget, deterministic operators and retrieval routes usually match or beat standard RLM at lower cost.
  - RLM was "less reliable" and cost **5.8–15.9x** more than the stronger alternatives.
  - An apparent advantage on open multi-document search did not survive a pre-registered equal-cap comparison after multiplicity correction.
  - The paper recommends reporting results as a task-conditional accuracy–cost frontier.
- **Not found:** a first-party rebuttal of either paper.

### 1.8 How RLM differs from neighbouring techniques

| | What's in the window | Who decides what is seen | Loss |
|---|---|---|---|
| Compaction / summarization | Summary + recent tail | A summarizer, at a threshold, ahead of time | Lossy, and the loss is irreversible from the agent's view |
| RAG | Retrieved chunks | A retriever (fixed index, query-time similarity) | Recall bounded by the retriever |
| Agent sub-delegation | Task description + child's verbal result | The parent, by *task*; the decomposition is often human-designed | Child result is a verbal summary |
| **RLM** | Query + metadata + small REPL outputs | The root LM, by *context*, through code it writes | None at the source, since the full input stays addressable; loss only in what the root chooses to read |

The blog draws the agent vs. RLM line explicitly: agents decompose by task, RLMs decompose by context [B]. Prime Intellect's version: "never actually summarizes context" [PI].

### 1.9 Implementations

- **`rlms` (alexzhang13/rlm)** [G]:
  - Supports OpenAI, Anthropic, OpenRouter, Portkey and vLLM backends.
  - Environments are `local` (in-process `exec`, "not for production"), `ipython`, `docker`, and the cloud sandboxes modal, prime, daytona and e2b.
  - Ships `RLMLogger` for JSONL trajectories, a web visualizer and a prime-rl training harness.
  - The README does not mention `max_depth` or async. **[unverified whether these exist in code]**
- **`dspy.RLM`** [D]:
  - Defaults: `max_iters=20`, `max_llm_calls=50`, `max_output_chars=10_000`.
  - Uses a cheaper `sub_lm` and injects `llm_query` and `llm_query_batched` (concurrent).
  - Ends with `SUBMIT(...)`, and falls back to extraction at the iteration cap.
  - Runs in a Deno/Pyodide WASM sandbox by default. Host `tools` run with host privileges outside the sandbox.
  - Returns a `trajectory` of reasoning, code and output per step.
  - Gives each call a fresh interpreter, so no variables persist across calls.

---

## Part 2 — What exists here

### 2.1 What's shipped

- **Strategy selection.** `lib/stateagent/agent/context_strategy.ex` defaults to `full_conversation` and keeps the selection durable in `session.started`. The default recent-turn limit is 2. `supported/2` accepts `summary_working_memory` only for `"native"` (line 115–118).
- **Projection.** `lib/stateagent/agent/context_projection.ex` defines a typed, versioned projection: objective, constraints, active and superseded decisions, facts with `source_event_ids`, delegated work, open questions, next actions, artifacts, and a cursor.
- **Integrator.** `lib/stateagent/agent/context_compiler.ex` is the integrator LLM call after each `turn.completed`. Its lifecycle events are `context.integration.started/request/response/completed/failed`. Only a validated `completed` event advances the projection, and a failure keeps the last valid one.
- **Assembly.** `lib/stateagent/runner/native/context_state.ex` builds each next-turn window from four parts:
  1. the system messages,
  2. an assistant-role, explicitly non-instructional projection message (pretty-printed JSON),
  3. recent turns bounded to 64 KiB and about 16k estimated tokens, with oversized turns dropped whole so tool pairs survive,
  4. the new user message.

  `restore/2` rebuilds the same state by folding the log.
- **Design doc:** `docs/summary-working-memory.md`.

### 2.2 What the evaluation found (harness in `lib/stateagent/eval/*`, `eval/README.md`)

- G1–G5 passed: quality parity at 9.8 vs 9.8, 100% traceability, 27/27 replay-exact boundaries, and failure recovery demonstrated.
- **G6 (cost) failed.** Summary used about 2.1x the input tokens per turn on turns 2+, even on the oversized-log fixture. The integrator consumed 254k input tokens, 4.6x the full arm's total.
- **Causes:**
  1. The projection is a 7–11 KB pretty-printed JSON that re-narrates trivia.
  2. The integrator re-reads every source event since its cursor, *including `llm.request` raws that contain the whole prior wire input*.
- **Still unfixed.** `@excluded_source_types` in `context_compiler.ex` (line 15) still does not exclude `llm.request`, and `projection_message/1` in `context_state.ex` still uses `Jason.encode!(..., pretty: true)`.
- **Limits of the probe:** short sessions (3 fixtures × 4 turns), the judge is the same model as the player, no delegation scenarios, one provider.

### 2.3 Relevant machinery we already have

- **Event spine.** Every raw `llm.request` and `llm.response` is stored. Follow-up rounds store deltas with `history_truncated`, and `Events.Sessions.reconstructed_messages/2` stitches them back together (`lib/stateagent/agent/loop.ex` ~line 378, `lib/stateagent/events/sessions.ex` ~line 507). The full history is therefore already an addressable, ordered, typed store. That is exactly what an RLM-style environment variable would hold.
- **Recursive delegation** (`lib/stateagent/delegation/*`, `lib/stateagent/tools/delegation.ex`):
  - A child is a full session on any compatible harness, with tree-level `depth`/`max_depth` (default 1) and `max_budget` (`delegation/budget.ex`).
  - The parent reads a *bounded* child result through `delegation_result`.
  - `delegate` has `requires_approval?: true`.
  - This is "agent sub-delegation by task" in the Part 1.8 table. It is heavyweight: a session per call, approval-gated, verbal result. It is not the cheap, programmatic, per-slice `llm_query` an RLM uses.
- **Native tools today** (`lib/stateagent/tools/`): bash, read_file (truncated past 50 kB), list_dir, delegation. There is no tool that reads the agent's own session history.
- **No in-turn bound.** In full-conversation mode the native loop passes the growing message list unchanged, and summary mode rebinds only between user turns. A long autonomous turn with many tool rounds grows without limit. Searching `lib/stateagent/agent` and `lib/stateagent/llm` found no handling for context-length errors.

---

## Part 3 — Comparison

### 3.1 Side by side

| Dimension | Compiled context (as built) | RLM-style "history as environment" |
|---|---|---|
| In the window | System prompt + projection JSON + last N verbatim turns + new message | System prompt + task + small metadata about history + whatever the agent pulled in this turn |
| Where full history lives | Event spine (complete), unreachable by the agent | Event spine, reachable through a query/REPL surface |
| Who decides what to drop | Integrator LLM, after every turn, ahead of need | Acting agent, at the moment of need |
| Who decides what to fetch | Nobody; omitted means gone from the agent's view | The agent, by search, read or slice |
| Recovery from a bad summary | None in-session (the projection only improves on the next integration) | Re-read the source events |
| Cost profile | Fixed overhead every turn (integrator call + projection tokens). Measured as worse on short sessions. Should improve only on long ones | Near zero when unused; spikes when the agent explores; heavy-tailed (P2 std ≥ mean; R2 5.8–15.9x) |
| Latency | One extra LLM call after each turn (async from the user's view, but the session stays `running`) | Extra rounds inside the turn that needs the history; sequential sub-calls are slow (P2, R1) |
| Failure modes | Stale or verbose projection; silent stagnation on repeated integration failure; lost detail | Under-use (PI) or over-use (thousands of sub-calls, P2); wrong slice chosen; plan or code returned as the answer; prompt-sensitive; weak models can't drive it |
| Determinism / replay | Strong: 27/27 replay-exact; the projection is an event | Each query and result can be an event, so it replays as well. The agent's *choices* aren't reproducible, but neither are an LLM's |
| Observability | Excellent: integrator I/O verbatim on the spine | Good if every query and sub-call is a normal tool event; RLM traces are long and need UI work (P2 needed a dedicated visualizer, G) |
| Prompt-injection surface | Projection labelled untrusted reference data | Retrieved raw tool output re-enters the window; it needs the same untrusted labelling |
| Evidence base | Our own probe (short sessions) | Single-long-prompt benchmarks; *no evidence for multi-turn agent sessions* |

### 3.2 Fit with our runners

| Runner | Can we control the window? | Compiled context | History-query tool | True RLM recursion (programmatic sub-LM over slices) |
|---|---|---|---|---|
| native | Yes; we build every request | Yes (shipped) | Yes, as a native tool | Yes: a tool such as `history_map(query, slice, prompt)` that we execute with cheap sub-calls, emitting events |
| claude | No; the CLI owns the thread and its own compaction **[unverified here]** | Only by starting a fresh provider conversation per turn | Yes, through a CLI or MCP server pointed at our spine (it has bash) | Partly: it can script loops in bash that call our CLI, but we don't own its window. P3 shows Claude Code doing poorly as an *RLM substitute* on these tasks |
| codex | No; opaque `thread_id` (`runner/codex.ex` `continue_turn/3`) | Same as claude | Same (CLI or MCP) | Same caveat |
| opencode | No; own session | Same as claude | Same (CLI or MCP) | Same caveat |

The useful observation: **the retrieval half of RLM is the only context feature that crosses all four runners.** Window construction, whether compaction or RLM's metadata-only root, stays native-only unless we run a fresh conversation per turn.

### 3.3 Options

**A. Pure compaction.**
- Watch estimated wire tokens against the model's window.
- At a threshold (between turns, *and* inside a long turn at a round boundary, keeping tool pairs whole), run the existing integrator and rebind.
- Emit `context.compaction.triggered/completed` events.
- Fix the projection and integrator bloat (§2.2) first: exclude `llm.request` from the sources and emit compact JSON with byte caps.
- *Pros:* smallest change; reuses the shipped and validated machinery; cost is paid only when it's needed, not every turn.
- *Cons:* still lossy and irreversible from the agent's view. This is the exact weakness P2 measures, where the compaction agent gets 0.1 on OOLONG-Pairs and 70.5 vs 91.3 on BrowseComp+.

**B. RLM-style: history as an environment variable.**
- The native root sees only a small history index (turn list, objective, recent tail).
- A REPL or tool surface lets it grep, read and slice the spine and run sub-LM maps over slices.
- *Pros:* nothing is lost; the agent decides; it fits the spine perfectly.
- *Cons:*
  - No evidence for multi-turn agents.
  - Heavy-tailed cost and latency.
  - Needs a sandboxed code REPL with an LM callback, a new security surface.
  - Fragile with weaker or cheaper models (P2 App. B; PI) — relevant because our default model is kimi-k3.
  - The skeptical audit (R2) says simpler routes usually win at matched budget.

**C. Hybrid (recommended): threshold-compacted working state + a read-only session-history tool, with optional bounded recursion later.**
1. Option A as the window policy, with the §2.2 fixes, triggered by threshold instead of every turn (or keep every-turn mode as the opt-in `summary_working_memory` and add an automatic threshold mode).
2. A native tool such as `session_history`, implemented as a bounded fold over `Events.list_session/1`. Every call is a normal tool event, and results are labelled untrusted. Operations:
   - `search(pattern, types, turns)` returns event ids and snippets.
   - `read(event_id | turn, max_bytes)` returns verbatim content.
   - `outline()` returns per-turn one-liners.

   Projection entries already carry `source_event_ids`, so the agent can follow a fact back to its evidence. A detail left out of the compacted state can then be recovered from the log.
3. Expose the same queries as a CLI or MCP surface so the claude, codex and opencode runners get retrieval without us owning their windows.
4. Later, behind a measurement gate: `history_map(slice_spec, prompt)`, which runs cheap sub-LM calls over slices in parallel (Elixir `Task.async_stream`, not a Python REPL). It emits events and is bounded by a per-turn sub-call budget like `dspy.RLM`'s `max_llm_calls`. This captures RLM's "programmatic recursion" benefit without arbitrary code execution. Our delegation machinery is the wrong tool for it, being too heavy and approval-gated.

**Why C.**
- It keeps everything the evaluation validated: quality parity, replay, failure semantics.
- It attacks the one weakness both P2 and our own design flag, that compaction forgets irreversibly.
- It pays the retrieval cost only on demand, which avoids the always-on overhead that failed G6.
- It does not bet on unproven RLM behaviour in multi-turn sessions or on weak-model code-driving.
- The evidence (P2 Obs. 3; R1; R2) says recursion helps only on dense, long, aggregation-heavy inputs. Most of our sessions are probably not that **[unmeasured]**, so recursion should be an opt-in tool, not the architecture.

### 3.4 Open questions

1. **Trigger:**
   - Does it compact *within* a long multi-round turn (a round boundary with tool pairs whole), or only between user turns as it does today? The in-turn case is where we can actually overflow.
   - What threshold applies: a fraction of the model window, an absolute token count, or per model from the catalog? Where does the model's window size come from?
2. **Default:** Is threshold compaction on by default for native, given that full-conversation today has no overflow handling at all? Or does it stay opt-in until a long-session eval exists?
3. **Integrator fixes first?** Are the two fixes from §2.2 (drop `llm.request` sources; compact, capped projection) a prerequisite? I recommend yes.
4. **History tool scope:**
   - Does it reach the current session only, or also the child delegation sessions in the same tree?
   - Is there a per-turn byte or call budget?
   - Do results count toward agent-turn token totals?
5. **Trust:** Raw tool output re-entering the window through the history tool reopens prompt injection. Do we use the same "untrusted reference data" wrapper, and is that enough?
6. **External runners:** Do we ship the CLI/MCP history surface to claude, codex and opencode now, or defer it? Do we accept that their window compaction stays theirs?
7. **Recursion:** Is `history_map` (sub-LM over slices) in scope at all before a long-session eval shows the plain search/read tool is insufficient? If so, which sub-model and what call cap?
8. **Evaluation:** Do we build a long-session fixture set before choosing a default? Candidates: 30+ turns, multi-round tool turns, one delegation, a detail needed 20 turns later, and an OOLONG-style aggregation over the session. Do we include a matched-budget non-recursive baseline, as R2 insists?
9. **Events:** Is the dedicated event type `context.compaction.*` alongside `context.integration.*`, or is compaction just an integration with `trigger: "threshold"`?
10. **Memory across sessions:** Does the session-history tool stay limited to one session, or grow into retrieval across sessions?

---

## Sources

- [B] Zhang & Khattab, "Recursive Language Models" blog, 2025-10-15 — https://alexzhang13.github.io/blog/2025/rlm/
- [P-abs] arXiv abstract and submission history (v1 2025-12-31, v2 2026-01-28, v3 2026-05-11) — https://arxiv.org/abs/2512.24601
- [P1] arXiv v1 — https://arxiv.org/abs/2512.24601v1
- [P2] arXiv v2 HTML (Algorithms 1–2, Table 1, Observations, App. B) — https://arxiv.org/html/2512.24601v2
- [P3] arXiv v3 HTML (depth 0–3, Claude Code baseline, §7 limitations, appendix prompts) — https://arxiv.org/html/2512.24601v3
- [G] Official library — https://github.com/alexzhang13/rlm (PyPI `rlms`: https://pypi.org/project/rlms/)
- [D] DSPy `dspy.RLM` API reference — https://dspy.ai/current/api/modules/RLM/ ; guide: https://dspy.ai/diving-deeper/rlm/
- [PI] Prime Intellect, "Recursive Language Models" / RLMEnv, 2026-01-01 — https://primeintellect.ai/blog/rlm
- [PA] Karten, Zhang, et al., "Prime Agent: A Self-Improving RLM Harness", arXiv 2608.23552, 2026-08-24 — https://arxiv.org/abs/2608.23552 (abstract only; the ARC-AGI-3 30%→95.5% figure is from the abstract page, and I did not read the paper body)
- [R1] Wang, "Think, But Don't Overthink: Reproducing Recursive Language Models", arXiv 2603.02615 — https://arxiv.org/abs/2603.02615
- [R2] Kaloidas, "When Are Recursive Language Models Useful? A Cost-Aware, Task-Conditional Evaluation", NeurIPS 2026 workshop — https://neurips.cc/virtual/2026/173797

**This repository:**
- Docs: `docs/summary-working-memory.md`, `eval/README.md`.
- Code: `lib/stateagent/agent/context_{strategy,projection,compiler}.ex`, `lib/stateagent/runner/native/context_state.ex`, `lib/stateagent/agent/loop.ex`, `lib/stateagent/events/sessions.ex`, `lib/stateagent/delegation/budget.ex`, `lib/stateagent/tools/delegation.ex`, `lib/stateagent/eval/*`.

**Unverified or not read:**
- The NeurIPS 2026 main-track acceptance (README and blog claim only).
- The full v3 changelog vs v2.
- R1's accuracy tables.
- The Prime Agent paper body.
- How the claude, codex and opencode CLIs compact their own context. I did not research their docs here.
- Whether `rlms` supports `max_depth` or async.
- The blog's absolute figure values (images).
