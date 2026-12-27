defmodule Stateagent.Eval.Report do
  @moduledoc """
  Aggregates evaluation probe results, evaluates the gate criteria (fixed
  before any measurement), and renders the run artifacts:
  `run.json`, per-session metric JSONs, judge JSONs, and `report.md`.
  """

  alias Stateagent.Eval.Harness.Result
  alias Stateagent.Eval.Metrics.SessionMetric

  @full :full_conversation
  @summary :summary_working_memory
  @full_name "full_conversation"
  @summary_name "summary_working_memory"

  @doc "Builds the aggregate map and evaluates every gate. Pure."
  def aggregate(results, judge_results, failure_demo) do
    by_fixture = Enum.group_by(results, & &1.fixture_id)

    fixtures =
      for {fixture_id, results} <- by_fixture,
          into: %{},
          do:
            {to_string(fixture_id),
             fixture_aggregate(
               results,
               Enum.filter(judge_results, &(&1.fixture_id == fixture_id))
             )}

    %{
      fixtures: fixtures,
      gates: gates(results, judge_results, failure_demo)
    }
  end

  defp reduction_ratio(full, summary) when is_number(full) and full > 0 and is_number(summary),
    do: (full - summary) / full

  defp reduction_ratio(_full, _summary), do: nil

  defp fixture_aggregate(results, judge_results) do
    full = Enum.filter(results, &(&1.strategy == @full))
    summary = Enum.filter(results, &(&1.strategy == @summary))

    full_turns2 = mean_turns2plus_input(full)
    summary_turns2 = mean_turns2plus_input(summary)

    reduction = reduction_ratio(full_turns2, summary_turns2)

    %{
      full: %{
        mean_input_tokens_turns2plus: full_turns2,
        mean_turn_latency_ms: mean_turn_latency(full),
        mean_output_tokens: mean_output(full)
      },
      summary: %{
        mean_input_tokens_turns2plus: summary_turns2,
        mean_turn_latency_ms: mean_turn_latency(summary),
        mean_output_tokens: mean_output(summary),
        mean_integration_latency_ms: mean_integration_latency(summary),
        integrator_input_tokens: integrator_tokens_of(summary, :input),
        integrator_output_tokens: integrator_tokens_of(summary, :output)
      },
      input_token_reduction_turns2plus: reduction,
      judged: Enum.map(judge_results, &judged_entry/1)
    }
  end

  defp judged_entry(judge) do
    criteria =
      Enum.map(judge.criteria, fn c ->
        {full_score, summary_score} =
          if to_string(judge.arm_a) == @summary_name do
            {c["b_score"], c["a_score"]}
          else
            {c["a_score"], c["b_score"]}
          end

        %{
          @full_name => full_score,
          @summary_name => summary_score,
          :id => c["id"],
          :note => c["note"]
        }
      end)

    winner =
      cond do
        judge.winner == "a" -> to_string(judge.arm_a)
        judge.winner == "b" -> to_string(judge.arm_b)
        true -> judge.winner
      end

    %{rep: judge.rep, winner: winner, criteria: criteria}
  end

  ## Aggregation helpers

  defp mean_turns2plus_input(results) do
    results
    |> Enum.flat_map(fn
      %Result{metric: %SessionMetric{} = metric} ->
        for turn <- metric.turns, turn.turn > 1, turn.input_tokens > 0, do: turn.input_tokens

      _other ->
        []
    end)
    |> mean_or_nil()
  end

  defp mean_turn_latency(results) do
    results
    |> Enum.flat_map(fn
      %Result{metric: %SessionMetric{} = metric} ->
        for turn <- metric.turns, is_number(turn.latency_ms), do: turn.latency_ms

      _other ->
        []
    end)
    |> mean_or_nil()
  end

  defp mean_output(results) do
    results
    |> Enum.flat_map(fn
      %Result{metric: %SessionMetric{} = metric} ->
        for turn <- metric.turns, turn.output_tokens > 0, do: turn.output_tokens

      _other ->
        []
    end)
    |> mean_or_nil()
  end

  defp mean_integration_latency(results) do
    results
    |> Enum.flat_map(fn
      %Result{metric: %SessionMetric{} = metric} ->
        for i <- metric.integrations, is_number(i.latency_ms), do: i.latency_ms

      _other ->
        []
    end)
    |> mean_or_nil()
  end

  defp integrator_tokens_of(results, kind) do
    results
    |> Enum.map(fn
      %Result{metric: %SessionMetric{} = metric} ->
        case kind do
          :input -> metric.integrator_input_tokens
          :output -> metric.integrator_output_tokens
        end

      _other ->
        0
    end)
    |> Enum.sum()
  end

  defp integrator_input(results), do: integrator_tokens_of(results, :input)

  defp mean_or_nil([]), do: nil
  defp mean_or_nil(values), do: Enum.sum(values) / length(values)

  ## Gates (fixed before measurement)

  def gates(results, judge_results, failure_demo) do
    summary_results = Enum.filter(results, &(&1.strategy == @summary))

    %{
      g1_quality_parity: g1(judge_results),
      g2_retention: g2(judge_results),
      g3_traceability: g3(summary_results),
      g4_replay_consistency: g4(summary_results),
      g5_failure_recovery: g5(failure_demo),
      g6_cost: g6(results)
    }
  end

  defp g1(judge_results) do
    judged = Enum.map(judge_results, &judged_entry(&1))

    all_scores =
      judged
      |> Enum.flat_map(& &1.criteria)
      |> Enum.flat_map(fn c ->
        [{@full_name, c[@full_name]}, {@summary_name, c[@summary_name]}]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      end)

    full_mean =
      all_scores
      |> Enum.filter(&match?({@full_name, _}, &1))
      |> Enum.map(&elem(&1, 1))
      |> mean_or_nil()

    summary_mean =
      all_scores
      |> Enum.filter(&match?({@summary_name, _}, &1))
      |> Enum.map(&elem(&1, 1))
      |> mean_or_nil()

    wins =
      Enum.count(judged, &(&1.winner == @summary_name))

    ties = Enum.count(judged, &(&1.winner == "tie"))
    comparisons = length(judged)
    share = if comparisons == 0, do: nil, else: (wins + ties) / comparisons

    worst = worst_criterion(judged)

    %{
      full_mean_rubric: full_mean,
      summary_mean_rubric: summary_mean,
      summary_wins_ties: wins + ties,
      comparisons: comparisons,
      wins_ties_share: share,
      worst_criterion: worst,
      pass:
        parity_ok?(full_mean, summary_mean) and share_ok?(share) and worst_criterion_ok?(worst)
    }
  end

  defp parity_ok?(full_mean, summary_mean),
    do: is_number(full_mean) and is_number(summary_mean) and summary_mean >= full_mean - 1.0

  defp share_ok?(share), do: is_number(share) and share >= 0.5

  defp worst_criterion(judged) do
    judged
    |> Enum.flat_map(& &1.criteria)
    |> Enum.group_by(& &1.id)
    |> Enum.map(fn {id, criteria} ->
      summary_mean =
        criteria |> Enum.map(& &1[@summary_name]) |> Enum.reject(&is_nil/1) |> mean_or_nil()

      full_mean =
        criteria |> Enum.map(& &1[@full_name]) |> Enum.reject(&is_nil/1) |> mean_or_nil()

      deficit =
        if is_number(summary_mean) and is_number(full_mean),
          do: summary_mean - full_mean,
          else: nil

      %{criterion: id, summary_mean: summary_mean, full_mean: full_mean, deficit: deficit}
    end)
    |> Enum.min_by(&(&1.deficit || 0), fn -> nil end)
  end

  defp worst_criterion_ok?(nil), do: true

  defp worst_criterion_ok?(worst) do
    worst.deficit == nil or worst.deficit >= -2.0
  end

  defp g2(judge_results) do
    retention = Enum.filter(judge_results, &(&1.fixture_id in [:constraints, :supersession]))

    judged = Enum.map(retention, &judged_entry(&1))

    full_mean =
      judged
      |> Enum.flat_map(& &1.criteria)
      |> Enum.map(& &1[@full_name])
      |> Enum.reject(&is_nil/1)
      |> mean_or_nil()

    summary_mean =
      judged
      |> Enum.flat_map(& &1.criteria)
      |> Enum.map(& &1[@summary_name])
      |> Enum.reject(&is_nil/1)
      |> mean_or_nil()

    %{
      full_mean_rubric: full_mean,
      summary_mean_rubric: summary_mean,
      pass:
        is_number(summary_mean) and summary_mean >= 7.0 and parity_ok?(full_mean, summary_mean)
    }
  end

  defp g3(summary_results) do
    checks = traces(summary_results)

    %{
      sessions: length(checks),
      all_ok: checks != [] and Enum.all?(checks, & &1.ok),
      unresolved: Enum.flat_map(checks, & &1.unresolved_ids)
    }
  end

  defp traces(results) do
    for %Result{metric: %SessionMetric{} = metric} <- results, do: metric.traceability
  end

  defp g4(summary_results) do
    checks =
      for %Result{metric: %SessionMetric{} = metric} <- summary_results do
        metric.replay_consistency
      end

    tool_pairs =
      for %Result{metric: %SessionMetric{} = metric} <- summary_results,
          turn <- metric.turns,
          turn.tool_pairs_intact != nil do
        turn.tool_pairs_intact
      end

    %{
      sessions: length(checks),
      boundaries: Enum.sum(Enum.map(checks, & &1.boundaries)),
      matched: Enum.sum(Enum.map(checks, & &1.matched)),
      all_match: checks != [] and Enum.all?(checks, & &1.all_match),
      tool_pairs_intact: tool_pairs != [] and Enum.all?(tool_pairs, & &1)
    }
  end

  defp g5(failure_demo) do
    %{
      # Not measured is neither passed nor failed.
      ok: if(failure_demo[:skipped], do: nil, else: failure_demo[:ok] == true),
      failed_integration_turn: failure_demo[:failed_integration_turn],
      integrations: failure_demo[:integrations],
      session_id: failure_demo[:session_id]
    }
  end

  defp g6(results) do
    reductions = fixture_reductions(results)

    mean_reduction = mean_or_nil(reductions)

    full_latency = results |> Enum.filter(&(&1.strategy == @full)) |> mean_turn_latency()
    summary_latency = results |> Enum.filter(&(&1.strategy == @summary)) |> mean_turn_latency()

    latency_ratio =
      if is_number(full_latency) and full_latency > 0 and is_number(summary_latency),
        do: summary_latency / full_latency,
        else: nil

    integrator_share = integrator_share(results)

    %{
      mean_input_token_reduction_turns2plus: mean_reduction,
      reduction_ok: is_number(mean_reduction) and mean_reduction >= 0.40,
      summary_to_full_turn_latency_ratio: latency_ratio,
      latency_ok: is_number(latency_ratio) and latency_ratio <= 2.0,
      integrator_token_share_of_full_session_input: integrator_share,
      integrator_ok: is_number(integrator_share) and integrator_share <= 0.25,
      pass: g6_pass?(mean_reduction, latency_ratio, integrator_share)
    }
  end

  defp g6_pass?(mean_reduction, latency_ratio, integrator_share) do
    is_number(mean_reduction) and mean_reduction >= 0.40 and
      is_number(latency_ratio) and latency_ratio <= 2.0 and
      is_number(integrator_share) and integrator_share <= 0.25
  end

  defp fixture_reductions(results) do
    results
    |> Enum.group_by(& &1.fixture_id)
    |> Enum.flat_map(fn {_fixture_id, rs} ->
      full = mean_turns2plus_input(Enum.filter(rs, &(&1.strategy == @full)))
      summary = mean_turns2plus_input(Enum.filter(rs, &(&1.strategy == @summary)))

      if is_number(full) and full > 0 and is_number(summary) do
        [(full - summary) / full]
      else
        []
      end
    end)
  end

  defp integrator_share(results) do
    full_input =
      results
      |> Enum.filter(&(&1.strategy == @full))
      |> Enum.map(fn
        %Result{metric: %SessionMetric{} = metric} -> metric.input_tokens
        _other -> 0
      end)
      |> Enum.sum()

    integrator_in = integrator_input(Enum.filter(results, &(&1.strategy == @summary)))

    if full_input > 0, do: integrator_in / full_input, else: nil
  end

  ## Artifacts

  def write_artifacts(outdir, results, judge_results, failure_demo, run_meta) do
    File.mkdir_p!(outdir)

    aggregate = aggregate(results, judge_results, failure_demo)

    run = %{
      meta: run_meta,
      sessions:
        Enum.map(results, fn
          %Result{metric: nil} = r ->
            %{
              session_id: r.session_id,
              strategy: r.strategy,
              fixture_id: r.fixture_id,
              rep: r.rep,
              error: inspect(r.error)
            }

          %Result{} = r ->
            %{
              session_id: r.session_id,
              strategy: r.strategy,
              fixture_id: r.fixture_id,
              rep: r.rep,
              responses: r.responses
            }
        end),
      failure_demo: jsonable(failure_demo)
    }

    File.write!(Path.join(outdir, "run.json"), Jason.encode!(run, pretty: true))

    File.write!(
      Path.join(outdir, "aggregate.json"),
      Jason.encode!(jsonable(aggregate), pretty: true)
    )

    Enum.each(results, fn
      %Result{metric: %SessionMetric{} = metric} ->
        File.write!(
          Path.join(outdir, "#{metric.session_id}.metrics.json"),
          Jason.encode!(jsonable(metric), pretty: true)
        )

      _other ->
        :ok
    end)

    Enum.each(judge_results, fn judge ->
      File.write!(
        Path.join(outdir, "judge-#{judge.fixture_id}-rep#{judge.rep}.json"),
        Jason.encode!(jsonable(judge), pretty: true)
      )
    end)

    File.write!(Path.join(outdir, "report.md"), render(aggregate, results, run_meta))
    aggregate
  end

  ## Markdown rendering

  defp render(aggregate, results, run_meta) do
    """
    # Evaluation probe report

    - Run: #{run_meta[:run_id]} (#{run_meta[:started_at]})
    - Worktree: #{run_meta[:git_sha]} on #{run_meta[:branch]}
    - Model: #{run_meta[:model]} (live Fireworks calls; judge = same model, temp 0.2)
    - Reps per fixture x strategy: #{run_meta[:reps]}
    - Sessions: #{run_meta[:sessions]} (ids in run.json; events in stateagent_dev.db)

    ## Cost (from the event spine)

    | Fixture | Strategy | mean input tok/turn (2+) | mean turn latency ms | mean output tok/turn |
    |---|---|---|---|---|
    #{fixture_rows(aggregate)}

    Input-token reduction (turns 2+), summary vs full, per fixture:

    #{reduction_rows(aggregate)}

    Integrator overhead (summary arm): #{integrator_line(aggregate)}

    ## Quality (pairwise judge, position-randomized, winner mapped back to strategy)

    #{judge_rows(aggregate)}

    ## Gates (fixed before measurement)

    #{gate_rows(aggregate)}

    ## Failure demo (G5)

    #{failure_demo_md(results, aggregate)}
    """
  end

  defp gates_summary_integrator(aggregate) do
    total_in =
      aggregate.fixtures
      |> Enum.map(fn {_id, f} -> f.summary.integrator_input_tokens end)
      |> Enum.sum()

    total_out =
      aggregate.fixtures
      |> Enum.map(fn {_id, f} -> f.summary.integrator_output_tokens end)
      |> Enum.sum()

    "input=#{total_in} tokens, output=#{total_out} tokens across all summary sessions " <>
      "(compiler re-reads every source event's full payload, including llm.request raws)"
  end

  defp integrator_line(aggregate), do: gates_summary_integrator(aggregate)

  defp fixture_rows(aggregate) do
    Enum.map_join(aggregate.fixtures, "\n", fn {fixture_id, f} ->
      """
      | #{fixture_id} | full | #{pp(f.full.mean_input_tokens_turns2plus)} | #{pp(f.full.mean_turn_latency_ms)} | #{pp(f.full.mean_output_tokens)} |
      | #{fixture_id} | summary | #{pp(f.summary.mean_input_tokens_turns2plus)} | #{pp(f.summary.mean_turn_latency_ms)} | #{pp(f.summary.mean_output_tokens)} |
      """
    end)
  end

  defp reduction_rows(aggregate) do
    Enum.map_join(aggregate.fixtures, "\n", fn {fixture_id, f} ->
      "- #{fixture_id}: #{pct(f.input_token_reduction_turns2plus)}"
    end)
  end

  defp judge_rows(aggregate) do
    Enum.map_join(aggregate.fixtures, "\n", fn {fixture_id, f} ->
      judged = f.judged || []

      tally =
        judged
        |> Enum.frequencies_by(& &1.winner)
        |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)

      {full_scores, summary_scores} =
        judged
        |> Enum.flat_map(& &1.criteria)
        |> Enum.reduce({[], []}, fn c, {fs, ss} ->
          fs = if is_number(c[@full_name]), do: [c[@full_name] | fs], else: fs
          ss = if is_number(c[@summary_name]), do: [c[@summary_name] | ss], else: ss
          {fs, ss}
        end)

      "- #{fixture_id}: winners [#{tally}]; mean criterion score — " <>
        "full=#{pp(mean_or_nil(full_scores))} summary=#{pp(mean_or_nil(summary_scores))}"
    end)
  end

  defp gate_rows(aggregate) do
    Enum.map_join(aggregate.gates, "\n", fn {name, g} ->
      pass =
        case g do
          %{pass: p} -> p
          %{all_ok: ok} -> ok
          %{all_match: ok} -> ok
          %{ok: ok} -> ok
          _other -> nil
        end

      detail =
        g
        |> Enum.reject(fn {k, _v} -> k == :pass end)
        |> Enum.map_join("; ", fn {k, v} -> "#{k}=#{pp(v)}" end)

      "- #{name}: #{gate_label(pass)} — #{detail}"
    end)
  end

  defp gate_label(true), do: "PASS"
  defp gate_label(false), do: "FAIL"
  defp gate_label(nil), do: "N/A"

  defp failure_demo_md(_results, aggregate) do
    demo = aggregate.gates.g5_failure_recovery

    "- session: #{demo.session_id || "n/a"}\n" <>
      "- failed integration turn: #{demo.failed_integration_turn || "n/a"}\n" <>
      "- integrations (turn, status): #{inspect(demo.integrations)}\n" <>
      "- ok: #{pp(demo.ok)}"
  end

  ## Helpers

  defp pp(nil), do: "n/a"

  defp pp(v) when is_float(v),
    do: :erlang.float_to_binary(Float.round(v, 1), decimals: 1)

  defp pp(v) when is_binary(v) or is_number(v) or is_atom(v), do: to_string(v)
  defp pp(v), do: inspect(v)

  defp pct(nil), do: "n/a"

  defp pct(v) when is_number(v) do
    :erlang.float_to_binary(v * 100, decimals: 1) <> "%"
  end

  defp jsonable(%struct{} = value) when is_atom(struct) do
    value |> Map.from_struct() |> jsonable()
  end

  defp jsonable(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), jsonable(v)} end)
  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  defp jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()
  defp jsonable(other), do: other
end
