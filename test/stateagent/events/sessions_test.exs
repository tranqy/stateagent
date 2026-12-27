defmodule Stateagent.Events.SessionsTest do
  use Stateagent.DataCase, async: false

  import Stateagent.EventsFixtures

  alias Stateagent.Events
  alias Stateagent.Events.Sessions
  alias Stateagent.Events.Transcript

  describe "list_summaries/0" do
    test "summarizes sessions with state, counts, and token sums" do
      ended = seed_completed_session()
      errored = seed_error_session()
      idle = seed_idle_session()
      running = seed_running_session()

      summaries = Sessions.list_summaries()
      by_id = Map.new(summaries, &{&1.session_id, &1})

      assert %{state: :ended, event_count: 10, input_tokens: 930, output_tokens: 82} =
               by_id[ended]

      assert %{state: :error, event_count: 4, input_tokens: 0, output_tokens: 0} =
               by_id[errored]

      assert %{state: :idle, event_count: 6, input_tokens: 420, output_tokens: 58} =
               by_id[idle]

      assert %{state: :running, event_count: 3} = by_id[running]

      # Most recently active first, with real DateTime bounds.
      assert Enum.map(summaries, & &1.session_id) == [running, idle, errored, ended]
      assert %DateTime{} = by_id[ended].started_at
      assert DateTime.compare(by_id[ended].started_at, by_id[ended].last_event_at) in [:lt, :eq]

      assert by_id[ended].last_event_id ==
               ended |> Events.list_session() |> List.last() |> Map.fetch!(:id)
    end
  end

  describe "apply_event/2" do
    test "folds live events consistently with list_summaries/0, through idle and ended" do
      session_id = seed_running_session()
      [summary] = Sessions.list_summaries()
      assert summary.state == :running

      {:ok, response} =
        Events.emit(session_id, "llm.response", %{
          "raw" => %{
            "choices" => [
              %{
                "index" => 0,
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => "done"}
              }
            ],
            "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 7, "total_tokens" => 107}
          },
          "turn" => 1,
          "round" => 1
        })

      {:ok, completed} =
        Events.emit(session_id, "turn.completed", %{"turn" => 1, "stop_reason" => "stop"})

      after_turn = summary |> Sessions.apply_event(response) |> Sessions.apply_event(completed)
      [requeried] = Sessions.list_summaries()

      assert after_turn == requeried
      assert after_turn.state == :idle
      assert after_turn.input_tokens == 100
      assert after_turn.last_event_id == completed.id

      {:ok, ended} =
        Events.emit(session_id, "session.ended", %{
          "reason" => "closed",
          "stop_reason" => "closed"
        })

      folded = Sessions.apply_event(after_turn, ended)
      [requeried] = Sessions.list_summaries()

      assert folded == requeried
      assert folded.state == :ended
      assert folded.last_event_id == ended.id
    end

    test "keeps context integration running until it completes or fails" do
      session_id = seed_idle_session()
      [idle_summary] = Sessions.list_summaries()

      {:ok, started} =
        Events.emit(session_id, "context.integration.started", %{"turn" => 1})

      running_summary = Sessions.apply_event(idle_summary, started)
      assert running_summary.state == :running
      assert hd(Sessions.list_summaries()).state == :running
      assert session_id |> Events.list_session() |> Sessions.state() == :running

      {:ok, completed} =
        Events.emit(session_id, "context.integration.completed", %{
          "turn" => 1,
          "projection" => %{}
        })

      idle_summary = Sessions.apply_event(running_summary, completed)
      assert idle_summary.state == :idle
      assert hd(Sessions.list_summaries()).state == :idle
      assert session_id |> Events.list_session() |> Sessions.state() == :idle

      {:ok, started} =
        Events.emit(session_id, "context.integration.started", %{"turn" => 2})

      {:ok, failed} =
        Events.emit(session_id, "context.integration.failed", %{
          "turn" => 2,
          "stage" => "request",
          "reason" => ":unavailable"
        })

      failed_summary =
        idle_summary
        |> Sessions.apply_event(started)
        |> Sessions.apply_event(failed)

      assert failed_summary.state == :idle
      assert hd(Sessions.list_summaries()).state == :idle
      assert session_id |> Events.list_session() |> Sessions.state() == :idle
    end

    test "summary turns do not become transiently idle before integration starts" do
      session_id = "sess-summary-state-#{System.unique_integer([:positive])}"

      {:ok, started} =
        Events.emit(session_id, "session.started", %{
          "prompt" => "Remember this",
          "context_strategy" => "summary_working_memory"
        })

      {:ok, turn_started} = Events.emit(session_id, "turn.started", %{"turn" => 1})
      {:ok, turn_completed} = Events.emit(session_id, "turn.completed", %{"turn" => 1})

      live_summary =
        nil
        |> Sessions.apply_event(started)
        |> Sessions.apply_event(turn_started)
        |> Sessions.apply_event(turn_completed)

      assert live_summary.context_strategy == "summary_working_memory"
      assert live_summary.state == :running
      requeried = hd(Sessions.list_summaries())
      assert requeried.context_strategy == live_summary.context_strategy
      assert requeried.state == :running
      assert session_id |> Events.list_session() |> Sessions.state() == :running

      {:ok, integration_started} =
        Events.emit(session_id, "context.integration.started", %{"turn" => 1})

      assert Sessions.apply_event(live_summary, integration_started).state == :running
    end
  end

  describe "state/1" do
    test "derives idle from the latest turn boundary" do
      idle = seed_idle_session()
      assert idle |> Events.list_session() |> Sessions.state() == :idle

      # A follow-up message alone keeps it idle; a new turn.started makes
      # it running again.
      {:ok, _} = Events.emit(idle, "message.user", %{"text" => "more", "turn" => 2})
      assert idle |> Events.list_session() |> Sessions.state() == :idle

      {:ok, _} = Events.emit(idle, "turn.started", %{"turn" => 2})
      assert idle |> Events.list_session() |> Sessions.state() == :running
    end

    test "derives paused and running across a round-budget extension" do
      session_id = seed_running_session()

      {:ok, paused} =
        Events.emit(session_id, "turn.paused", %{
          "turn" => 1,
          "reason" => "max_turns_exceeded",
          "rounds_used" => 25,
          "max_turns" => 25
        })

      events = Events.list_session(session_id)
      assert Sessions.state(events) == :paused
      paused_summary = hd(Sessions.list_summaries())
      assert paused_summary.state == :paused

      {:ok, extended} =
        Events.emit(session_id, "turn.extended", %{"turn" => 1, "additional_rounds" => 10})

      summary = Sessions.apply_event(paused_summary, extended)
      assert summary.state == :running
      assert extended.id > paused.id
      assert session_id |> Events.list_session() |> Sessions.state() == :running
    end
  end

  describe "stats/1" do
    test "computes tokens, turns, rounds, per-turn breakdown, tool latency, and duration" do
      session_id = seed_completed_session()
      events = Events.list_session(session_id)

      stats = Sessions.stats(events)

      assert stats.input_tokens == 930
      assert stats.output_tokens == 82
      assert stats.turns == 1
      assert stats.rounds == 2
      assert stats.event_count == 10
      assert is_integer(stats.duration_ms)

      assert [%{turn: 1, input_tokens: 930, output_tokens: 82, rounds: 2}] = stats.per_turn

      assert [%{name: "bash", tool_use_id: "call_01", is_error: false, latency_ms: latency}] =
               stats.tool_calls

      assert is_float(latency) and latency >= 0
    end

    test "excludes context integrator usage consistently from list and detail totals" do
      session_id = seed_idle_session()

      {:ok, _} =
        Events.emit(session_id, "context.integration.response", %{
          "turn" => 1,
          "raw" => %{
            "choices" => [],
            "usage" => %{"prompt_tokens" => 9_000, "completion_tokens" => 800}
          }
        })

      [summary] = Sessions.list_summaries()
      stats = session_id |> Events.list_session() |> Sessions.stats()

      assert summary.input_tokens == 420
      assert summary.output_tokens == 58
      assert stats.input_tokens == summary.input_tokens
      assert stats.output_tokens == summary.output_tokens
    end

    test "attributes usage to the turn opened by the latest turn.started" do
      session_id = seed_idle_session()

      {:ok, _} = Events.emit(session_id, "message.user", %{"text" => "again", "turn" => 2})
      {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 2})

      {:ok, _} =
        Events.emit(session_id, "llm.response", %{
          "raw" => %{
            "choices" => [
              %{
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => "x"}
              }
            ],
            "usage" => %{"prompt_tokens" => 40, "completion_tokens" => 4, "total_tokens" => 44}
          },
          "turn" => 2,
          "round" => 1
        })

      stats = session_id |> Events.list_session() |> Sessions.stats()

      assert stats.turns == 2

      assert [
               %{turn: 1, input_tokens: 420, output_tokens: 58, rounds: 1},
               %{turn: 2, input_tokens: 40, output_tokens: 4, rounds: 1}
             ] = stats.per_turn
    end
  end

  describe "rebuild_messages/1" do
    test "rebuilds history from the last request plus its completed response" do
      session_id = seed_idle_session()
      messages = session_id |> Events.list_session() |> Sessions.rebuild_messages()

      assert [
               %{"role" => "user", "content" => "Say hello"},
               %{"role" => "assistant", "content" => "Hello!"}
             ] = messages
    end

    test "truncates an unfinished trailing round and returns [] with no requests" do
      running = seed_running_session()
      messages = running |> Events.list_session() |> Sessions.rebuild_messages()

      # The request went out but no response came back: history stops at
      # the request's own messages.
      assert [%{"role" => "user", "content" => "List the files in the project"}] = messages

      {:ok, _} = Events.emit("sess-no-requests", "session.started", %{"prompt" => "x"})
      assert Sessions.rebuild_messages(Events.list_session("sess-no-requests")) == []
    end
  end

  describe "Transcript.fold/1" do
    test "folds events into turn divider, prompt, assistant, paired tool, and ended items" do
      session_id = seed_completed_session()
      items = session_id |> Events.list_session() |> Transcript.fold()

      # The turn divider is hoisted above the prompt that opened the turn.
      assert [
               %{kind: :turn, turn: 1},
               %{kind: :prompt, text: "What time is it in Tokyo?"},
               %{kind: :assistant, text: "I'll check the current time in Tokyo.", turn: 1},
               %{kind: :tool, name: "bash", result: result},
               %{kind: :assistant, turn: 1},
               %{kind: :ended, stop_reason: "closed"}
             ] = items

      assert result.content == "Sun Aug 24 22:14:03 JST 2026"
      refute result.is_error
    end

    test "folds message.user and hoists the next turn divider above it" do
      session_id = seed_idle_session()

      {:ok, _} =
        Events.emit(session_id, "message.user", %{"text" => "And in French?", "turn" => 2})

      {:ok, _} = Events.emit(session_id, "turn.started", %{"turn" => 2})

      items = session_id |> Events.list_session() |> Transcript.fold()

      assert [
               %{kind: :turn, turn: 1},
               %{kind: :prompt},
               %{kind: :assistant, text: "Hello!"},
               %{kind: :turn, turn: 2},
               %{kind: :user, text: "And in French?", turn: 2}
             ] = items
    end

    test "folds a resumed session.started into a resume marker" do
      session_id = seed_idle_session()

      {:ok, _} =
        Events.emit(session_id, "session.started", %{
          "resumed" => true,
          "message_count" => 2,
          "turns_so_far" => 1
        })

      assert %{kind: :resumed} =
               session_id |> Events.list_session() |> Transcript.fold() |> List.last()
    end

    test "a tool call without a result stays pending" do
      session_id = seed_running_session()

      {:ok, _} =
        Events.emit(session_id, "tool.call", %{
          "id" => "toolu_99",
          "name" => "read_file",
          "input" => %{"path" => "mix.exs"}
        })

      items = session_id |> Events.list_session() |> Transcript.fold()
      assert %{kind: :tool, name: "read_file", result: nil} = List.last(items)
    end

    test "incremental apply equals the full fold, including live provenance" do
      session_id = seed_completed_session()

      Events.emit(session_id, "permission.check", %{
        "tool_use_id" => "call_09",
        "name" => "bash",
        "input" => %{"command" => "ls"},
        "status" => "pending"
      })

      {:ok, allowed} =
        Events.emit(session_id, "permission.check", %{
          "tool_use_id" => "call_09",
          "name" => "bash",
          "input" => %{"command" => "ls"},
          "status" => "allowed"
        })

      {:ok, result} =
        Events.emit(
          session_id,
          "tool.result",
          %{
            "tool_use_id" => "call_09",
            "name" => "bash",
            "content" => "files",
            "is_error" => false
          },
          causation_id: allowed.event_id,
          provenance: Events.provenance(:tool, "bash", executor: Events.actor(:os, "shell"))
        )

      {:ok, _} =
        Events.emit(session_id, "llm.request", %{"turn" => 2, "round" => 1},
          causation_id: result.event_id
        )

      events = Events.list_session(session_id)

      incremental =
        Enum.reduce(events, Transcript.init(), fn event, acc ->
          elem(Transcript.apply_event(acc, event), 0)
        end)
        |> Transcript.items()

      assert incremental == Transcript.fold(events)

      # The allowed timeline carries executor + resumed provenance, folded
      # on arrival.
      permission = Enum.find(incremental, &(&1.kind == :permission))

      assert permission.status == :allowed
      assert permission.execution_provenance
      assert permission.resumed_provenance
    end
  end

  describe "materialized summaries" do
    test "emit folds events into summary rows transactionally" do
      session_id = seed_completed_session()

      row = Stateagent.Repo.get(Stateagent.Events.Sessions.Summary, session_id)
      assert row.event_count == 10
      assert row.state == "ended"
      assert row.input_tokens == 930
      assert row.output_tokens == 82
      assert row.context_strategy == nil

      assert row.last_event_id ==
               session_id |> Events.list_session() |> List.last() |> Map.fetch!(:id)

      # list_summaries reads the materialized rows, newest first.
      assert hd(Sessions.list_summaries()).session_id == session_id
    end

    test "backfills rows for sessions whose events predate the table" do
      session_id = unique_session_id()

      # Bypass emit (as a pre-table log would): no summary row exists.
      %{id: first_id} =
        Stateagent.Repo.insert!(%Stateagent.Events.Event{
          session_id: session_id,
          type: "session.started",
          payload: %{"prompt" => "legacy"},
          at: DateTime.utc_now(),
          event_id: Ecto.UUID.generate()
        })

      Stateagent.Repo.insert!(%Stateagent.Events.Event{
        session_id: session_id,
        type: "session.ended",
        payload: %{"stop_reason" => "closed"},
        at: DateTime.utc_now(),
        event_id: Ecto.UUID.generate()
      })

      [summary] = Sessions.list_summaries() |> Enum.filter(&(&1.session_id == session_id))
      assert summary.event_count == 2
      assert summary.state == :ended
      assert summary.last_event_id > first_id

      # The backfilled row is now materialized: a subsequent emit folds on
      # top of it instead of resetting the counters.
      {:ok, _} = Events.emit(session_id, "message.user", %{"text" => "again", "turn" => 2})

      row = Stateagent.Repo.get(Stateagent.Events.Sessions.Summary, session_id)
      assert row.event_count == 3
    end

    test "apply_event keeps the persisted-id cursor on deferred broadcasts" do
      session_id = seed_running_session()
      [summary] = Sessions.list_summaries() |> Enum.filter(&(&1.session_id == session_id))

      deferred = %Events.Event{
        id: nil,
        session_id: session_id,
        type: "llm.token",
        payload: %{"raw" => %{"delta" => "x"}},
        at: DateTime.utc_now(),
        event_id: Ecto.UUID.generate()
      }

      advanced = Sessions.apply_event(summary, deferred)

      assert advanced.event_count == summary.event_count + 1
      assert advanced.last_event_id == summary.last_event_id
    end
  end

  describe "derived state across resume and late tokens" do
    # Each script is checked against all three derivations.
    defp derived_states(script) do
      session_id = unique_session_id()

      events =
        Enum.map(script, fn {type, payload} ->
          {:ok, event} = Events.emit(session_id, type, payload)
          event
        end)

      folded = Enum.reduce(events, nil, &Sessions.apply_event(&2, &1))
      stored = Stateagent.Repo.get!(Sessions.Summary, session_id)
      Stateagent.Repo.delete!(stored)
      backfilled = Enum.find(Sessions.list_summaries(), &(&1.session_id == session_id))

      %{
        incremental: folded.state,
        stored: Sessions.decode_state(stored.state),
        full: Sessions.state(events),
        backfill: backfilled.state
      }
    end

    defp all(state), do: %{incremental: state, stored: state, full: state, backfill: state}

    @started {"session.started", %{"prompt" => "hi"}}
    @turn {"turn.started", %{"turn" => 1}}
    @completed {"turn.completed", %{"turn" => 1}}
    @ended {"session.ended", %{"reason" => "closed"}}
    @resumed {"session.started", %{"resumed" => true}}
    @token {"llm.token", %{"raw" => %{}}}
    @error {"error", %{"stage" => "llm.request"}}
    @reaped {"os.reaped", %{"reason" => "task_crash"}}
    @tool_error {"error", %{"stage" => "tool.call", "reason" => "unknown_tool"}}

    test "a resumed session is idle, runs again, and can end again" do
      closed = [@started, @turn, @completed, @ended]

      assert derived_states(closed) == all(:ended)
      assert derived_states(closed ++ [@resumed]) == all(:idle)
      assert derived_states(closed ++ [@resumed, @turn]) == all(:running)
      assert derived_states(closed ++ [@resumed, @turn, @completed]) == all(:idle)
      assert derived_states(closed ++ [@resumed, @ended]) == all(:ended)
    end

    test "resume makes a paused, failed or interrupted session idle" do
      for last <- [{"turn.paused", %{"turn" => 1}}, @error, {"llm.request", %{}}] do
        assert derived_states([@started, @turn, last, @resumed]) == all(:idle)
      end
    end

    test "a resumed summary-context session is idle, then waits for integration" do
      strategy = %{"context_strategy" => "summary_working_memory"}
      resumed = {"session.started", Map.put(strategy, "resumed", true)}
      script = [{"session.started", strategy}, @turn, @completed, @ended, resumed]

      assert derived_states(script) == all(:idle)
      assert derived_states(script ++ [@turn, @completed]) == all(:running)
    end

    test "late tokens never change the state" do
      assert derived_states([@started, @turn, @token, @error, @token, @token]) == all(:error)
      assert derived_states([@started, @turn, @completed, @token]) == all(:idle)
      assert derived_states([@started, @turn, @completed, @ended, @token]) == all(:ended)
      assert derived_states([@started, @turn, @token]) == all(:running)
    end

    test "a mid-turn context integration leaves the turn running" do
      started = {"session.started", %{"context_strategy" => "summary_working_memory"}}

      for trigger <- ~w(threshold judge checkpoint), outcome <- ~w(completed failed) do
        payload = %{"turn" => 1, "trigger" => trigger}
        integration_started = {"context.integration.started", payload}
        integration_ended = {"context.integration.#{outcome}", payload}
        mid_turn = [started, @turn, integration_started, integration_ended]

        assert derived_states(mid_turn) == all(:running)
        assert derived_states(mid_turn ++ [{"llm.request", %{}}]) == all(:running)
        assert derived_states(mid_turn ++ [@completed]) == all(:running)

        turn_end = {"context.integration.completed", %{"turn" => 1, "trigger" => "turn_end"}}
        assert derived_states(mid_turn ++ [@completed, turn_end]) == all(:idle)
      end
    end

    test "an integration without a trigger still ends the turn" do
      started = {"session.started", %{"context_strategy" => "summary_working_memory"}}
      integrating = [started, @turn, @completed, {"context.integration.started", %{"turn" => 1}}]

      assert derived_states(integrating) == all(:running)

      for outcome <- ~w(completed failed) do
        ended = {"context.integration.#{outcome}", %{"turn" => 1}}
        assert derived_states(integrating ++ [ended]) == all(:idle)
      end
    end

    test "an error lasts until a turn boundary or a resume" do
      # A crashed turn is recorded first, then its processes are reaped.
      neutral = [{"message.user", %{"text" => "again"}}, @reaped]

      for before <- [[@started, @turn], [@started, @turn, @completed], [@started, @resumed]],
          next <- neutral do
        failed = before ++ [@error, next]

        assert derived_states(failed) == all(:error)
        assert derived_states(failed ++ [@turn]) == all(:running)
        assert derived_states(failed ++ [@resumed]) == all(:idle)
      end
    end

    # A live session shows its message form only when idle, so a runner that
    # survives an error has to end the turn after it.
    test "an error followed by the end of its turn is idle" do
      recovered = [@started, @turn, @error, @completed]

      assert derived_states(recovered) == all(:idle)
      assert derived_states(recovered ++ [@turn]) == all(:running)
      assert derived_states(recovered ++ [@turn, @error, @completed]) == all(:idle)
    end

    test "a failed tool call does not end the turn" do
      failed_call = [@started, @turn, @tool_error]

      assert derived_states(failed_call) == all(:running)
      assert derived_states(failed_call ++ [{"tool.result", %{}}]) == all(:running)
      assert derived_states([@started, @turn, @error, @tool_error]) == all(:error)
    end

    test "the derivations agree on generated event orders" do
      integrations =
        for type <- ~w(started completed failed),
            payload <- [%{}, %{"trigger" => "turn_end"}, %{"trigger" => "threshold"}],
            do: {"context.integration.#{type}", payload}

      alphabet =
        integrations ++
          [@turn, @completed, @ended, @resumed, @token, @error, @tool_error, @reaped] ++
          [
            {"turn.paused", %{"turn" => 1}},
            {"turn.extended", %{"turn" => 1}},
            {"message.user", %{"text" => "more"}},
            {"llm.request", %{}}
          ]

      # ExUnit seeds :rand, so `--seed` replays the same orders.
      scripts =
        for strategy <- ~w(summary_working_memory full_conversation), _ <- 1..200 do
          tail = for _ <- 1..Enum.random(1..8), do: Enum.random(alphabet)
          [{"session.started", %{"context_strategy" => strategy}} | tail]
        end

      disagreements =
        for script <- scripts,
            states = derived_states(script),
            states |> Map.values() |> Enum.uniq() |> length() > 1,
            do: {script, states}

      assert disagreements == []
    end

    test "a late token does not move the last activity back" do
      session_id = seed_error_session()
      [summary] = Sessions.list_summaries() |> Enum.filter(&(&1.session_id == session_id))

      late = %Events.Event{
        session_id: session_id,
        type: "llm.token",
        payload: %{},
        at: DateTime.add(summary.last_event_at, -1, :second),
        event_id: Ecto.UUID.generate()
      }

      assert Sessions.apply_event(summary, late).last_event_at == summary.last_event_at
    end
  end

  describe "llm.request history truncation" do
    test "rebuild_messages stitches full histories and delta follow-ups" do
      session_id = unique_session_id()
      user = %{"role" => "user", "content" => "What time is it in Tokyo?"}
      assistant = %{"role" => "assistant", "content" => "Checking.", "tool_calls" => []}
      tool_msg = %{"role" => "tool", "tool_call_id" => "call_01", "content" => "10pm"}

      {:ok, _} =
        Events.emit(session_id, "session.started", %{"prompt" => "What time is it in Tokyo?"})

      {:ok, _} =
        Events.emit(session_id, "llm.request", %{
          "raw" => %{"model" => "m", "messages" => [user]},
          "turn" => 1,
          "round" => 1
        })

      {:ok, response} =
        Events.emit(session_id, "llm.response", %{
          "raw" => %{
            "choices" => [
              %{"index" => 0, "finish_reason" => "tool_calls", "message" => assistant}
            ],
            "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2}
          },
          "turn" => 1,
          "round" => 1
        })

      # Follow-up round: only the delta past the previous request's history.
      {:ok, _} =
        Events.emit(session_id, "llm.request", %{
          "raw" => %{"model" => "m", "messages" => [assistant, tool_msg]},
          "turn" => 1,
          "round" => 2,
          "history_truncated" => %{"omitted_messages" => 1, "recorded_messages" => 2}
        })

      {:ok, _} =
        Events.emit(session_id, "llm.response", %{
          "raw" => %{
            "choices" => [
              %{
                "index" => 0,
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => "It is 10pm."}
              }
            ],
            "usage" => %{"prompt_tokens" => 20, "completion_tokens" => 5}
          },
          "turn" => 1,
          "round" => 2,
          "caused_by" => response.event_id
        })

      messages = session_id |> Events.list_session() |> Sessions.rebuild_messages()

      assert [
               %{"role" => "user", "content" => "What time is it in Tokyo?"},
               %{"role" => "assistant", "content" => "Checking.", "tool_calls" => []},
               %{"role" => "tool", "tool_call_id" => "call_01", "content" => "10pm"},
               %{"role" => "assistant", "content" => "It is 10pm."}
             ] = messages
    end
  end
end
