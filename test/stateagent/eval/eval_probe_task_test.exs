defmodule Stateagent.Eval.EvalProbeTaskTest do
  # Not async: it swaps the global Mix shell and shares the database connection.
  use Stateagent.DataCase, async: false

  alias Mix.Tasks.EvalProbe
  alias Stateagent.Events
  alias Stateagent.Events.Event

  @demo_id "sess-eval-plan150-failure_demo-summary_working_memory-rep1"

  @tag :tmp_dir
  test "--judge-only starts no session and keeps the previous evidence", %{tmp_dir: tmp_dir} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Quiet)
    on_exit(fn -> Mix.shell(shell) end)

    test_pid = self()

    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)

    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      send(test_pid, :provider_called)
      Plug.Conn.send_resp(conn, 500, "no provider in this test")
    end)

    {:ok, evidence} = Events.emit(@demo_id, "session.started", %{"prompt" => "earlier demo"})
    outdir = Path.join(tmp_dir, "report")

    args = ~w(--judge-only --no-judge --fixtures constraints --reps 1 --outdir) ++ [outdir]
    assert :ok = EvalProbe.run(args)

    assert [%Event{event_id: event_id}] = Repo.all(Event)
    assert event_id == evidence.event_id
    refute_received :provider_called

    run = outdir |> Path.join("run.json") |> File.read!() |> Jason.decode!()
    assert run["failure_demo"]["skipped"]

    # A gate that was not measured is neither passed nor failed.
    report = outdir |> Path.join("report.md") |> File.read!()
    assert report =~ "- g5_failure_recovery: N/A"
  end
end
