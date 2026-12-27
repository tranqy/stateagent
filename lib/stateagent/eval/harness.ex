defmodule Stateagent.Eval.Harness do
  @moduledoc """
  Live-session driver for the evaluation probe.

  Runs one fixture under one context strategy against the configured live
  LLM (Fireworks; requires FIREWORKS_API_KEY — `source ~/.zshrc` first),
  collects each turn's final response text, closes the session, and
  returns the session id plus its event-log metrics. Committed tests do
  NOT run this module live; they use `Stateagent.Eval.Metrics` over
  stubbed, seeded events.
  """

  alias Stateagent.Agent
  alias Stateagent.Eval.Fixtures
  alias Stateagent.Eval.Metrics
  alias Stateagent.Events

  @await_timeout 300_000
  @recent_turns 2

  defmodule Result do
    @moduledoc false
    defstruct [:session_id, :strategy, :fixture_id, :rep, :responses, :metric, :error]
  end

  @doc """
  Runs fixture `rep` times under each strategy and returns results.

  Options:

    * `:strategies` — default `[:full_conversation, :summary_working_memory]`
    * `:reps` — repetitions per fixture x strategy (default 3)
    * `:fixtures` — fixture ids (default all)
    * `:integration_fun` — 2-arity `fun(session_id, body)` overriding the
      context-compiler LLM call (used for the failure-injection demo)
  """
  def run(opts \\ []) do
    strategies = Keyword.get(opts, :strategies, [:full_conversation, :summary_working_memory])
    reps = Keyword.get(opts, :reps, 3)
    fixture_ids = Keyword.get(opts, :fixtures, Enum.map(Fixtures.all(), & &1.id))

    fixtures = Enum.map(fixture_ids, &Fixtures.by_id/1)

    for fixture <- fixtures, strategy <- strategies, rep <- 1..reps do
      run_session(fixture, strategy, rep, opts)
    end
  end

  @doc "Runs one fixture once under one strategy with a deterministic session id."
  def run_session(fixture, strategy, rep, opts \\ []) do
    session_id = Keyword.get(opts, :session_id) || session_id(fixture.id, strategy, rep)
    purge_session(session_id)

    case run_turns(session_id, fixture, strategy, opts) do
      {:ok, responses} ->
        Agent.close(session_id)

        metric =
          session_id
          |> Events.list_session()
          |> then(&Metrics.session_metrics(session_id, &1, context_recent_turns: @recent_turns))

        %Result{
          session_id: session_id,
          strategy: strategy,
          fixture_id: fixture.id,
          rep: rep,
          responses: responses,
          metric: metric
        }

      {:error, stage, reason} ->
        %Result{
          session_id: session_id,
          strategy: strategy,
          fixture_id: fixture.id,
          rep: rep,
          responses: %{},
          metric: nil,
          error: {stage, reason}
        }
    end
  end

  @doc """
  Reconstructs Result structs for already-run deterministic session ids by
  folding their event logs (no sessions are started). Lets a crashed
  reporting/judging phase be re-run without re-paying the live sessions.
  """
  def results_from_db(fixture_ids, reps, opts \\ []) do
    strategies = Keyword.get(opts, :strategies, [:full_conversation, :summary_working_memory])

    for fixture_id <- fixture_ids, strategy <- strategies, rep <- 1..reps do
      session_id = session_id(fixture_id, strategy, rep)
      events = Events.list_session(session_id)

      responses =
        events
        |> Enum.filter(&(&1.type == "turn.completed"))
        |> Map.new(&{&1.payload["turn"], &1.payload["final_text"]})

      metric =
        Metrics.session_metrics(session_id, events, context_recent_turns: @recent_turns)

      %Result{
        session_id: session_id,
        strategy: strategy,
        fixture_id: fixture_id,
        rep: rep,
        responses: responses,
        metric: metric
      }
    end
  end

  @doc """
  The failure-recovery demonstration (gate G5): a summary session whose
  context integrator is injected to fail on turn 2 (the second
  integration call). Verifies the turn still completes, the previous
  projection is retained, and a later integration succeeds.
  """
  def failure_demo do
    fixture = Fixtures.by_id(:constraints)
    session_id = session_id(:failure_demo, :summary_working_memory, 1)

    integration_calls = :counters.new(1, [:atomics])

    integration_fun = fn body ->
      :counters.add(integration_calls, 1, 1)
      n = :counters.get(integration_calls, 1)

      if n == 2 do
        {:error, :injected_failure}
      else
        Stateagent.LLM.ChatCompletions.create_chat_completion(body)
      end
    end

    result =
      run_session(fixture, :summary_working_memory, 1,
        session_id: session_id,
        context_integration_fun: integration_fun
      )

    {result, recovery_report(result)}
  end

  defp recovery_report(%Result{metric: nil}), do: %{ok: false, reason: :session_failed}

  defp recovery_report(%Result{session_id: sid, metric: metric}) do
    events = Events.list_session(sid)
    failed = Enum.find(events, &(&1.type == "context.integration.failed"))

    integrations = metric.integrations

    %{
      ok:
        failed != nil and
          Enum.any?(metric.turns, &(&1.turn == 2 and &1.input_tokens > 0)) and
          Enum.any?(integrations, &(&1.status == "context.integration.completed")) and
          Enum.any?(
            integrations,
            &(&1.turn == 3 and &1.status == "context.integration.completed")
          ),
      failed_integration_turn: failed && failed.payload["turn"],
      integrations: Enum.map(integrations, &{&1.turn, &1.status}),
      replay_consistency: metric.replay_consistency,
      session_id: sid
    }
  end

  ## Internals

  defp run_turns(session_id, fixture, strategy, opts) do
    [first | rest] = fixture.turns

    start_opts =
      [
        session_id: session_id,
        context_strategy: strategy,
        context_recent_turns: @recent_turns,
        system: Fixtures.system_prompt(),
        stream: false,
        runner: Stateagent.Runner.Native
      ]
      |> maybe_put_integration_fun(opts)

    case start_session(first, start_opts) do
      {:ok, ^session_id} ->
        with :ok <- await(session_id),
             {:ok, responses} <-
               send_remaining(session_id, fixture, rest, %{1 => final_text(session_id, 1)}) do
          {:ok, responses}
        end

      {:ok, other} ->
        {:error, :unexpected_session_id, other}

      {:error, reason} ->
        {:error, :start, reason}
    end
  end

  # The harness headlessly confirms the operator-approval acknowledgement —
  # the same launch-boundary contract the Observatory's confirmation button
  # fulfills (see Stateagent.Agent.Session's test helper for the pattern).
  defp start_session(prompt, opts) do
    case Agent.start_session(prompt, opts) do
      {:error, {:permission_acknowledgement_required, acknowledgement}} ->
        Agent.start_session(
          prompt,
          Keyword.put(opts, :permission_acknowledgement, acknowledgement)
        )

      result ->
        result
    end
  end

  defp maybe_put_integration_fun(start_opts, opts) do
    case Keyword.get(opts, :context_integration_fun) do
      nil -> start_opts
      fun -> Keyword.put(start_opts, :context_integration_fun, fun)
    end
  end

  defp send_remaining(_session_id, _fixture, [], responses), do: {:ok, responses}

  defp send_remaining(session_id, fixture, [message | rest], responses) do
    turn = map_size(responses) + 1

    case Agent.send_message(session_id, message) do
      :ok ->
        with :ok <- await(session_id) do
          responses = Map.put(responses, turn, final_text(session_id, turn))
          send_remaining(session_id, fixture, rest, responses)
        end

      {:error, reason} ->
        {:error, :send_message, reason}
    end
  end

  defp await(session_id) do
    case Agent.await_idle(session_id, @await_timeout) do
      :ok -> :ok
      {:error, reason} -> {:error, :await, reason}
    end
  end

  defp final_text(session_id, turn) do
    session_id
    |> Events.list_session()
    |> Enum.find(&(&1.type == "turn.completed" and &1.payload["turn"] == turn))
    |> case do
      nil -> nil
      event -> event.payload["final_text"]
    end
  end

  # Re-runs use the same deterministic ids: purge the previous attempt's
  # events and temporary workspace first. Hard-guarded to eval-owned ids so
  # no other session's data can ever be touched.
  defp purge_session(session_id) do
    unless String.starts_with?(session_id, "sess-eval-plan150-"),
      do: raise("refusing to purge non-eval session #{session_id}")

    alias Stateagent.Repo

    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM events WHERE session_id = ?", [session_id])

    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM session_summaries WHERE session_id = ?", [
      session_id
    ])

    File.rm_rf!(Path.join(".tmp", session_id))
    :ok
  end

  defp session_id(fixture_id, strategy, rep) do
    "sess-eval-plan150-#{fixture_id}-#{strategy}-rep#{rep}"
  end
end
