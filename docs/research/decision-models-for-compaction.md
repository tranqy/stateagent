# Decision models (Jev, Kev and others) for continuous compaction

Researched 2026-11-22. Nearly every source is a late-2026 preprint, a README or a vendor post. Benchmark numbers are mostly self-reported and none are peer-reviewed.

## What they are

A **decision model**, also called a "System-1" or "typed" decision model, gets three inputs: a **state** (text or JSON), a **question**, and a **set of options supplied by the caller**. In one forward pass it returns a probability for every option, without generating any text. The question types are:
- `noul`: yes or no.
- `choice`: one of 1 to 255 options.
- `score`: a rating on levels.

| Model | Who | Open? | Notes |
|---|---|---|---|
| **Jev** | TypeSafe AI | Closed, API only | Trained with RLCD ("RL for Calibrated Decisions"), which has no published objective. Takes at most 255 options and has no temperature or seed. Probabilities come on a 0.01 grid, and about 1% of answers change when the same request is repeated. Priced around $0.042/M input tokens, with output free. |
| **Kev** | Jared Palmer | Apache-2.0 weights and code | Implements Jev's API (`POST /v1/systemone`). Sizes: 0.8B, 4B, 9B (LoRA plus a pointer head on Qwen3.5) and 27B (full weights). Validated context is 8K tokens, 64K for the 27B. Runs on MLX on Apple Silicon. Kev-4B is also on OpenRouter. |
| **Laya** | Unnamed (open-weight) | Open | Less accurate than Jev on 9 of 11 agent-harness decision points. It changes 30% of answers when the option order is reversed. |
| **SII-Decision-4B/27B** | Authors of the JEVal paper | Open | Distills an LLM's reasoning into a first-token decision. The 27B matches Jev on JEVal and answers in about 0.1 s. |

Kev's measured latency:
- Kev-4B on an H100: about 18 ms model time and about 37 ms p50 over HTTP.
- On an M5 Mac: 136 ms when the text is cached and 721 ms on new text.

Kev's accuracy against Jev:

| | Kev | Jev |
|---|---|---|
| Kev's own dev set | 0.851 (Kev-27B) | 0.857 |
| Knowledge (MMLU-Pro) | 0.675 | 0.840 |

## Can one introduce new options?

**No.** Jev and Kev score only the options the caller passes in. Neither generates new ones, and Kev has no built-in abstain option either. What a decision model *can* do is choose among options that a generative model proposed: an LLM such as the integrator proposes, and the decision model decides. "The integrator suggests a new projection section, and a decision model judges whether it's worth keeping" fits that split. "The decision model invents the section" does not.

## Known limits that matter here

- **Reasoning ceiling.** These models can't make a decision that an LLM makes only by writing out intermediate steps. They answer 97.5% of the items one LLM forward pass solves, and only 74% of the rest (What Can't Jev Decide?).
- **Stale state passes straight through.** Given a stale summary, Jev follows it. Its confidence flags its own errors but not errors inherited from the input, and an explicit or trained hand-off option doesn't catch those either. **For us, this means a decision model reading the projection can't tell us the projection is wrong.** Checking the projection takes a model that reasons, or `session_history` lookups.
- **Repeated updates to one entity interfere.** Accuracy falls to 53–80% when the answer depends on 16 updates to the same record, which is the "is this fact still current after many edits" case.
- **Long chains compound errors.** On τ-bench, fast local decisions cut episode time but lowered task success.
- **Overconfident.** These models often pick the most likely outcome and still overstate its probability, so a threshold has to be set on held-out data. One self-audit missed its 5% error target by up to 17% because the threshold was set in-sample.
- **Savings shrink once honestly measured.** One harness study's claimed 23.9% cost saving fell to 4.3% once it counted the cost of the pre-screen. Zero-shot model routing was no better than chance.
- **Option order and option names matter.** Laya flips 30% of answers when the order is reversed. Typed models follow an option's *name* more than its definition, so options need clear names.

## Where one could fit in continuous compaction

1. **The item 3 trigger: option D's "judge", made cheap.** At each tool-round boundary, ask a `noul` question such as "Did this round finish a sub-task?" or "Should we integrate now?". The state is the current objective plus the last round (it must fit Kev's 8K), and the size threshold stays as the backstop. This is exactly the bounded, fixed-option, recurring, latency-sensitive decision these models are built for. The cost is one call per round: tens of milliseconds on a GPU, but hundreds on this Mac with local Kev. Fireworks doesn't host Jev or Kev, so it would also mean a second provider (OpenRouter, TypeSafe, or running Kev locally).
2. **Pruning decisions inside the integration turn.** Ask, per entry, "active, superseded or stale?" The interference and stale-state limits above argue against this. The LLM integrator already sees the new evidence, so leave pruning there.
3. **`session_history` relevance gating.** Ask "is this event relevant to the query?". Decision models did no better than ties on RAG relevance gating, so this gains little.
4. **Judging in the item 5 eval.** "Actor, Judge, or Teacher?" finds that models that are weak *actors* are good *judges* when they see the whole trajectory, and that Jev worked well as an RL teacher (ALFWorld 72.8% → 82.9%). A cheap judge could score "did the projection keep what turn N+20 needed?" across many eval sessions.

**Recommendation.** Don't put a decision model in the loop yet. Ship the item 3 size threshold first, then measure where the threshold triggers. If an eval shows that integrating at sub-task seams beats integrating by size alone, trying Kev-4B as the seam judge is a small, self-contained experiment: the open weights and the Jev-compatible API mean no lock-in. The first realistic place for one is as a judge in the item 5 eval.

## Sources
- [What Can't Jev Decide? Probing the Limits of One-Pass Decision Models](https://arxiv.org/abs/2610.24929)
- [Actor, Judge, or Teacher? Understanding Decision Models in Long-Horizon Agents](https://arxiv.org/abs/2611.17167)
- [General Decision Models: Benchmarking and Insights Beyond Jev (JEVal)](https://arxiv.org/abs/2610.03935)
- [Fast Models, Slow Evidence: System-1 Decision Models for LLM Agent Harnesses](https://arxiv.org/abs/2610.02267)
- [Kev README](https://raw.githubusercontent.com/jaredpalmer/kev/main/README.md) · [Kev 4B on OpenRouter](https://openrouter.ai/jaredpalmer/kev-4b)
- [Type-Safe Is Not Error-Free](https://arxiv.org/pdf/2609.26758) · [Typed Decision Models: An Early Evidence Audit](https://arxiv.org/pdf/2609.32160)
- [Jev vs Kev (Towards AI)](https://pub.towardsai.net/jev-vs-kev-the-two-decision-models-changing-how-ai-agents-make-choices-bff61bea6224) (could not be fetched, 403)
