defmodule Stateagent.Runner.Native.SeamJudgeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Stateagent.Runner.Native.SeamJudge

  setup do
    previous = Application.get_env(:stateagent, :seam_judge)
    on_exit(fn -> Application.put_env(:stateagent, :seam_judge, previous) end)
    :ok
  end

  describe "settings/1" do
    test "is off by default" do
      assert SeamJudge.settings([]) == nil
      assert SeamJudge.settings(seam_judge: [base_url: "http://kev.test"]) == nil
    end

    test "is on when enabled with somewhere to send" do
      assert settings =
               SeamJudge.settings(seam_judge: [enabled: true, base_url: "http://kev.test"])

      assert settings[:base_url] == "http://kev.test"
      # Test config's plug is kept, so nothing reaches the network.
      assert settings[:plug] == {Req.Test, Stateagent.LLM.SystemOne}

      assert SeamJudge.settings(seam_judge: [enabled: true]) == nil
      assert SeamJudge.settings(seam_judge: [enabled: true, client: fn _, _ -> :ok end])
    end

    test "the session option merges over app config, and false turns it off" do
      Application.put_env(:stateagent, :seam_judge,
        enabled: true,
        base_url: "http://kev.test",
        threshold: 0.7
      )

      assert SeamJudge.settings([])[:threshold] == 0.7
      assert SeamJudge.settings(seam_judge: [threshold: 0.9])[:threshold] == 0.9
      assert SeamJudge.settings(seam_judge: [enabled: false]) == nil
      assert SeamJudge.settings(seam_judge: false) == nil
    end

    test "threshold and model fall back to defaults" do
      assert SeamJudge.threshold([]) == 0.8
      assert SeamJudge.threshold(threshold: 1.5) == 0.8
      assert SeamJudge.threshold(threshold: 0.6) == 0.6
      assert SeamJudge.model([]) == "kev-latest"
    end
  end

  describe "request_body/3" do
    test "asks one noul question on the objective plus the last round" do
      body = SeamJudge.request_body("Fix the parser", round("list_dir", "lib/\ntest/"), [])

      assert %{
               "model" => "kev-latest",
               "state" => state,
               "questions" => %{"seam" => %{"type" => "noul", "criteria" => criteria}}
             } = body

      assert Map.keys(criteria) == ["false", "true"]
      assert state =~ "Objective:\nFix the parser"
      assert state =~ ~s(call list_dir: {"path":"."})
      assert state =~ "result: lib/\ntest/"
    end

    test "bounds the state to max_state_bytes, keeping every part and valid UTF-8" do
      huge = String.duplicate("é", 50_000)
      last_round = round("read_file", huge) ++ [%{"role" => "tool", "content" => huge}]

      for max <- [12_000, 4_000, 500] do
        state = SeamJudge.request_body(huge, last_round, max_state_bytes: max)["state"]
        assert byte_size(state) <= max
        assert String.valid?(state)
        assert state =~ "Objective:"
        assert state =~ "call read_file"
      end

      # The default fits Kev's validated 8K-token context with room to spare.
      state = SeamJudge.request_body(huge, last_round, [])["state"]
      assert byte_size(state) <= 12_000
      assert String.split(state, "result: ") |> length() == 3
    end
  end

  describe "ask/2" do
    setup do
      %{body: SeamJudge.request_body("goal", round("list_dir", "ok"), [])}
    end

    test "returns P(yes) from a fake client", %{body: body} do
      client = fn ^body, _settings -> {:ok, answer(0.93)} end
      assert {:ok, 0.93, %{"answers" => _}} = SeamJudge.ask(body, client: client)
    end

    test "a malformed answer, an error, a crash and a timeout are errors", %{body: body} do
      assert {:error, :malformed_answer} =
               SeamJudge.ask(body, client: fn _, _ -> {:ok, %{"answers" => %{}}} end)

      assert {:error, :malformed_answer} =
               SeamJudge.ask(body, client: fn _, _ -> {:ok, answer(1.5)} end)

      assert {:error, :down} = SeamJudge.ask(body, client: fn _, _ -> {:error, :down} end)

      capture_log(fn ->
        assert {:error, {:client_crashed, _}} =
                 SeamJudge.ask(body, client: fn _, _ -> raise "boom" end)
      end)

      hang = fn _, _ ->
        receive do
          :never -> :ok
        end
      end

      assert {:error, :timeout} = SeamJudge.ask(body, client: hang, timeout_ms: 50)
    end

    test "the default client is the HTTP client", %{body: body} do
      Req.Test.stub(Stateagent.LLM.SystemOne, &Req.Test.json(&1, answer(0.2)))

      assert {:ok, 0.2, _} =
               SeamJudge.ask(body,
                 base_url: "http://kev.test",
                 plug: {Req.Test, Stateagent.LLM.SystemOne}
               )
    end
  end

  defp answer(p), do: %{"answers" => %{"seam" => %{"type" => "noul", "noul" => p}}}

  defp round(name, result) do
    [
      %{
        "role" => "assistant",
        "content" => "",
        "tool_calls" => [
          %{"id" => "c1", "function" => %{"name" => name, "arguments" => ~s({"path":"."})}}
        ]
      },
      %{"role" => "tool", "tool_call_id" => "c1", "content" => result}
    ]
  end
end
