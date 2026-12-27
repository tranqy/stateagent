defmodule Mix.Tasks.EvalProbe do
  @moduledoc """
  Evaluation probe: compiled projection vs full-conversation
  context strategy, measured live against the configured LLM provider.

  Requires FIREWORKS_API_KEY in the environment (`source ~/.zshrc`).
  Writes artifacts to eval/results/<run_id>/ and prints a summary.

  ## Options

    * `--reps N` — repetitions per fixture x strategy (default 3)
    * `--fixtures a,b,c` — subset of fixture ids (default: all)
    * `--no-judge` — skip the pairwise judging pass
    * `--no-failure-demo` — skip the G5 integration-failure demonstration
    * `--judge-only` — recover session results from the event log of a
      previous run, then judge and write. Starts no session and deletes
      nothing, so it also skips the failure demonstration; the judge itself
      still calls the provider unless `--no-judge` is given
    * `--outdir PATH` — artifact directory (default eval/results/<timestamp>)

  Runs in :dev against the dev database. Session ids are deterministic
  (`sess-eval-plan150-*`), so a run without `--judge-only` first deletes the
  events and temporary workspaces of the previous run's sessions with the same
  ids. Other sessions are never touched.
  """

  use Mix.Task

  alias Stateagent.Eval.Harness
  alias Stateagent.Eval.Judge
  alias Stateagent.Eval.Report

  @requirements ["app.start"]

  @switches [
    reps: :integer,
    fixtures: :string,
    judge: :boolean,
    failure_demo: :boolean,
    outdir: :string,
    judge_only: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: @switches)

    reps = Keyword.get(opts, :reps, 3)
    fixture_ids = fixture_ids(opts)
    judge? = Keyword.get(opts, :judge, true)
    judge_only? = Keyword.get(opts, :judge_only, false)
    # The demo runs a live session and replaces the previous demo's events.
    failure_demo? = not judge_only? and Keyword.get(opts, :failure_demo, true)
    outdir = outdir(opts)

    Mix.shell().info("Evaluation probe: fixtures=#{inspect(fixture_ids)} reps=#{reps}")

    results =
      if judge_only? do
        Mix.shell().info("Recovering session results from the event log (no sessions run)...")
        Harness.results_from_db(fixture_ids, reps)
      else
        Harness.run(fixtures: fixture_ids, reps: reps)
      end

    print_results(results)

    judge_results =
      if judge? do
        Mix.shell().info("Judging pairwise (position-randomized)...")
        judge(results)
      else
        []
      end

    {_demo, demo_report} =
      if failure_demo? do
        Mix.shell().info("Running integration-failure demo (G5)...")
        Harness.failure_demo()
      else
        {nil, %{ok: false, skipped: true}}
      end

    if failure_demo? do
      Mix.shell().info("Failure demo: #{inspect(demo_report)}")
    end

    failed = Enum.filter(results, &(&1.error != nil))

    run_meta = %{
      run_id: Path.basename(outdir),
      started_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      git_sha: git_sha(),
      branch: git_branch(),
      model: Stateagent.LLM.ChatCompletions.default_model(),
      reps: reps,
      sessions: length(results),
      errors: length(failed)
    }

    aggregate = Report.write_artifacts(outdir, results, judge_results, demo_report, run_meta)

    Mix.shell().info("Artifacts: #{outdir}")
    print_gates(aggregate)
    :ok
  end

  defp fixture_ids(opts) do
    case Keyword.get(opts, :fixtures) do
      nil ->
        Enum.map(Stateagent.Eval.Fixtures.all(), & &1.id)

      csv ->
        csv
        |> String.split(",", trim: true)
        |> Enum.map(&String.to_existing_atom(String.trim(&1)))
    end
  end

  defp outdir(opts) do
    case Keyword.get(opts, :outdir) do
      nil ->
        timestamp = DateTime.utc_now() |> Calendar.strftime("%Y%m%d-%H%M%S")
        Path.expand("eval/results/#{timestamp}")

      dir ->
        Path.expand(dir)
    end
  end

  @doc false
  def judge(results) do
    by_fixture = Enum.group_by(results, &{&1.fixture_id, &1.rep})

    by_fixture
    |> Enum.sort()
    |> Enum.flat_map(fn {{fixture_id, rep}, pair_results} ->
      full = Enum.find(pair_results, &(&1.strategy == :full_conversation))
      summary = Enum.find(pair_results, &(&1.strategy == :summary_working_memory))

      if full && summary && full.responses != %{} && summary.responses != %{} do
        fixture = Stateagent.Eval.Fixtures.by_id(fixture_id)

        [
          Judge.pairwise(fixture, strings(full.responses), strings(summary.responses), rep: rep)
        ]
      else
        []
      end
    end)
  end

  defp strings(responses), do: Map.new(responses, fn {k, v} -> {to_string(k), v} end)

  defp print_results(results) do
    Enum.each(results, fn
      %Harness.Result{error: nil} = r ->
        turns = Enum.map_join(r.metric.turns, "/", & &1.input_tokens)
        replay = r.metric.replay_consistency.all_match
        trace = r.metric.traceability.ok

        Mix.shell().info(
          "  #{r.session_id}: tokens(in)=[#{turns}] replay_ok=#{replay} trace_ok=#{trace}"
        )

      %Harness.Result{} = r ->
        Mix.shell().info("  #{r.session_id}: ERROR #{inspect(r.error)}")
    end)
  end

  defp print_gates(aggregate) do
    Mix.shell().info("Gates:")

    Enum.each(aggregate.gates, fn {name, g} ->
      pass =
        case g do
          %{pass: p} -> p
          %{all_ok: ok} -> ok
          %{all_match: ok} -> ok
          %{ok: ok} -> ok
          _other -> nil
        end

      Mix.shell().info("  #{name}: #{inspect(pass)}")
    end)
  end

  defp git_sha do
    {sha, 0} = System.cmd("git", ["rev-parse", "--short", "HEAD"])
    String.trim(sha)
  rescue
    _ -> "unknown"
  end

  defp git_branch do
    {branch, 0} = System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"])
    String.trim(branch)
  rescue
    _ -> "unknown"
  end
end
