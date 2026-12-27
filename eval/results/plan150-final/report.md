# Evaluation probe report

- Run: plan150-final (2026-09-13T19:43:02.909081Z)
- Model: accounts/fireworks/models/kimi-k3 (live Fireworks calls; judge = same model, temp 0.2)
- Reps per fixture x strategy: 3
- Sessions: 18 (ids in run.json; events in stateagent_dev.db)

## Cost (from the event spine)

| Fixture | Strategy | mean input tok/turn (2+) | mean turn latency ms | mean output tok/turn |
|---|---|---|---|---|
| constraints | full | 1294.7 | 4094.3 | 198.3 |
| constraints | summary | 2952.7 | 3712.4 | 177.1 |

| staleness | full | 2417.2 | 4331.1 | 174.0 |
| staleness | summary | 3871.8 | 3812.1 | 147.4 |

| supersession | full | 1141.0 | 3606.8 | 168.7 |
| supersession | summary | 2788.8 | 3489.7 | 145.4 |


Input-token reduction (turns 2+), summary vs full, per fixture:

- constraints: -128.1%
- staleness: -60.2%
- supersession: -144.4%

Integrator overhead (summary arm): input=254202 tokens, output=90375 tokens across all summary sessions (compiler re-reads every source event's full payload, including llm.request raws)

## Quality (pairwise judge, position-randomized, winner mapped back to strategy)

- constraints: winners [full_conversation=1, summary_working_memory=2]; mean criterion score — full=9.6 summary=9.5
- staleness: winners [tie=3]; mean criterion score — full=9.8 summary=9.8
- supersession: winners [full_conversation=1, summary_working_memory=1, tie=1]; mean criterion score — full=9.8 summary=9.7

## Gates (fixed before measurement)

- g1_quality_parity: PASS — comparisons=9; worst_criterion=%{full_mean: 9.777777777777779, summary_mean: 9.222222222222221, deficit: -0.5555555555555571, criterion: "R3"}; full_mean_rubric=9.7; summary_mean_rubric=9.7; summary_wins_ties=7; wins_ties_share=0.8
- g2_retention: PASS — full_mean_rubric=9.7; summary_mean_rubric=9.6
- g3_traceability: PASS — sessions=9; unresolved=[]; all_ok=true
- g4_replay_consistency: PASS — matched=27; sessions=9; tool_pairs_intact=true; boundaries=27; all_match=true
- g5_failure_recovery: PASS — ok=true; session_id=sess-eval-plan150-failure_demo-summary_working_memory-rep1; integrations=[{1, "context.integration.completed"}, {2, "context.integration.failed"}, {3, "context.integration.completed"}, {4, "context.integration.completed"}]; failed_integration_turn=2
- g6_cost: FAIL — mean_input_token_reduction_turns2plus=-1.1; reduction_ok=false; summary_to_full_turn_latency_ratio=0.9; latency_ok=true; integrator_token_share_of_full_session_input=4.6; integrator_ok=false

## Failure demo (G5)

- session: sess-eval-plan150-failure_demo-summary_working_memory-rep1
- failed integration turn: 2
- integrations (turn, status): [{1, "context.integration.completed"}, {2, "context.integration.failed"}, {3, "context.integration.completed"}, {4, "context.integration.completed"}]
- ok: true
