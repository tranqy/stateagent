defmodule Stateagent.Runner.OpenCodeTest do
  use Stateagent.DataCase, async: false

  import Plug.Conn

  alias Stateagent.Events
  alias Stateagent.Runner.OpenCode
  alias Stateagent.Test.RunnerSelectionPolicy
  alias Stateagent.Workspaces.Workspace

  setup do
    Req.Test.verify_on_exit!()
    :ok
  end

  test "creates a session, prompts it, and captures raw HTTP exchanges" do
    test_pid = self()

    Req.Test.expect(OpenCode, 2, fn conn ->
      {:ok, raw_body, conn} = read_body(conn)
      send(test_pid, {:request, conn.request_path, conn.query_string, Jason.decode!(raw_body)})

      case conn.request_path do
        "/session" ->
          conn
          |> put_resp_header("x-opencode-version", "test")
          |> json(%{"id" => "ses_open_code"})

        "/session/ses_open_code/message" ->
          json(conn, %{
            "info" => %{"role" => "assistant", "finish" => "stop"},
            "parts" => [
              %{"type" => "reasoning", "text" => "hidden"},
              %{"type" => "text", "text" => "Hello "},
              %{"type" => "text", "text" => "world"}
            ]
          })
      end
    end)

    workspace = workspace("stateagent-session")
    assert {:ok, result} = OpenCode.first_turn("hello", runner_opts(workspace: workspace))
    assert result.runner_state == "ses_open_code"
    assert result.final_text == "Hello world"
    assert result.stop_reason == "stop"

    # OpenCode names the model differently here than in the message request,
    # and refuses a body with any other key.
    assert_receive {:request, "/session", query, create_body}

    assert create_body == %{
             "model" => %{"providerID" => "anthropic", "id" => "claude-sonnet"}
           }

    assert URI.decode_query(query) == %{"directory" => workspace.path}

    assert_receive {:request, "/session/ses_open_code/message", "",
                    %{
                      "model" => %{
                        "providerID" => "anthropic",
                        "modelID" => "claude-sonnet"
                      },
                      "parts" => [%{"type" => "text", "text" => "hello"}]
                    }}

    events = Events.list_session("stateagent-session")

    assert Enum.map(events, & &1.type) ==
             ~w(turn.started runner.raw runner.raw llm.request runner.raw runner.raw llm.response turn.completed)

    [
      _,
      create_request,
      create_response,
      llm_request,
      prompt_request,
      prompt_response,
      normalized,
      completed
    ] =
      events

    assert create_request.payload["raw"]["method"] == "POST"

    assert create_request.payload["raw"]["url"] =~
             URI.encode_query(%{"directory" => workspace.path})

    # runner.raw payloads are redacted at the emit boundary: response headers
    # are credential-bearing, so the whole map is replaced.
    assert create_response.payload["raw"]["headers"] == "[REDACTED]"

    assert prompt_request.payload["raw"]["body"]["parts"] == [
             %{"type" => "text", "text" => "hello"}
           ]

    assert List.last(prompt_response.payload["raw"]["body"]["parts"])["text"] == "world"
    assert llm_request.payload["raw"]["messages"] == [%{"role" => "user", "content" => "hello"}]

    assert get_in(normalized.payload, ["raw", "choices", Access.at(0), "message", "content"]) ==
             "Hello world"

    assert completed.causation_id == normalized.event_id
    assert Enum.all?(events, &(&1.correlation_id == "correlation-1"))
  end

  test "continues with the opaque OpenCode session id" do
    workspace = workspace("stateagent-session")

    Req.Test.expect(OpenCode, fn conn ->
      assert conn.request_path == "/session/ses_existing/message"
      {:ok, raw_body, conn} = read_body(conn)

      assert Jason.decode!(raw_body) == %{
               "model" => %{
                 "providerID" => "anthropic",
                 "modelID" => "claude-sonnet"
               },
               "parts" => [%{"type" => "text", "text" => "again"}]
             }

      json(conn, %{
        "info" => %{"role" => "assistant"},
        "parts" => [%{"type" => "text", "text" => "continued"}]
      })
    end)

    assert {:ok, result} =
             OpenCode.continue_turn(
               "ses_existing",
               "again",
               runner_opts(turn: 2, workspace: workspace)
             )

    assert result.runner_state == "ses_existing"
    assert result.final_text == "continued"
    assert result.turn == 2

    events = Events.list_session("stateagent-session")
    refute Enum.any?(events, &String.starts_with?(&1.type, "workspace."))
  end

  test "an invalid workspace directory fails observably before HTTP" do
    session_id = "opencode-invalid-cwd"
    missing = Path.join(System.tmp_dir!(), "missing-#{Ecto.UUID.generate()}")

    assert {:error, {:invalid_workspace, ^missing, :enoent}} =
             OpenCode.first_turn(
               "hello",
               runner_opts(
                 session_id: session_id,
                 workspace: %Workspace{
                   kind: :temporary,
                   path: missing,
                   project_id: nil,
                   session_id: session_id
                 }
               )
             )

    assert [%{type: "error", payload: %{"reason" => reason}}] =
             Events.list_session(session_id)

    assert reason =~ "invalid_workspace"
  end

  test "emits one trailing error and preserves continuation state on HTTP failure" do
    Req.Test.expect(OpenCode, fn conn -> json(conn, %{"error" => "busy"}, 409) end)

    assert {:error, {:http_error, 409, %{"error" => "busy"}}, "ses_existing"} =
             OpenCode.continue_turn("ses_existing", "again", runner_opts(turn: 2))

    events = Events.list_session("stateagent-session")

    assert Enum.map(events, & &1.type) ==
             ~w(turn.started llm.request runner.raw runner.raw error)

    assert List.last(events).causation_id == Enum.at(events, 3).event_id
  end

  test "surfaces an assistant error as unrecoverable" do
    Req.Test.expect(OpenCode, fn conn ->
      json(conn, %{
        "info" => %{"error" => %{"name" => "MessageAbortedError"}},
        "parts" => []
      })
    end)

    assert {:error, {:open_code_error, %{"name" => "MessageAbortedError"}}, "ses_existing"} =
             OpenCode.continue_turn("ses_existing", "again", runner_opts())

    assert Events.list_session("stateagent-session") |> List.last() |> Map.fetch!(:type) ==
             "error"

    refute OpenCode.recoverable?(:anything)
  end

  test "rejects a legacy model override before contacting OpenCode" do
    session_id = "opencode-conflict"

    assert {:error, {:selection_option_conflict, "opencode", :model, _selected, "ambient/model"}} =
             OpenCode.first_turn(
               "do not launch",
               runner_opts(session_id: session_id, model: "ambient/model")
             )

    assert [%{type: "error", payload: %{"reason" => "selection_policy_rejected"}}] =
             Events.list_session(session_id)
  end

  describe "persona snapshot injection" do
    test ":layer rides the message body's system field" do
      test_pid = self()

      Req.Test.expect(OpenCode, 2, fn conn ->
        prompt_response(conn, test_pid)
      end)

      opts = runner_opts(persona_snapshot: persona("layer", "Be terse."))
      assert {:ok, _result} = OpenCode.first_turn("hello", opts)

      assert_receive {:request_body, "/session/ses_open_code/message", body}
      assert body["system"] == "Be terse."
    end

    test ":replace degrades to :layer — OpenCode prepends its own prompt server-side" do
      test_pid = self()

      Req.Test.expect(OpenCode, 2, fn conn ->
        prompt_response(conn, test_pid)
      end)

      opts = runner_opts(persona_snapshot: persona("replace", "You are someone else."))
      assert {:ok, _result} = OpenCode.first_turn("hello", opts)

      assert_receive {:request_body, "/session/ses_open_code/message", body}
      assert body["system"] == "You are someone else."
    end

    test "a per-call system override outranks the persona" do
      test_pid = self()

      Req.Test.expect(OpenCode, 2, fn conn ->
        prompt_response(conn, test_pid)
      end)

      opts =
        runner_opts(
          system: "custom",
          persona_snapshot: persona("replace", "You are someone else.")
        )

      assert {:ok, _result} = OpenCode.first_turn("hello", opts)

      assert_receive {:request_body, "/session/ses_open_code/message", body}
      assert body["system"] == "custom"
    end
  end

  describe "orchestration mode prompt composition" do
    test "prompt feeder rides the message body's system field" do
      test_pid = self()

      Req.Test.expect(OpenCode, 2, fn conn ->
        prompt_response(conn, test_pid)
      end)

      opts = runner_opts(orchestration_pattern: :prompt_feeder)
      assert {:ok, _result} = OpenCode.first_turn("hello", opts)

      assert_receive {:request_body, "/session/ses_open_code/message", body}
      assert body["system"] == Stateagent.Agent.OrchestrationMode.instructions(:prompt_feeder)
    end
  end

  defp prompt_response(conn, test_pid) do
    {:ok, raw_body, conn} = read_body(conn)

    case conn.request_path do
      "/session" ->
        send(test_pid, {:request_body, "/session", Jason.decode!(raw_body)})

        conn
        |> put_resp_header("x-opencode-version", "test")
        |> json(%{"id" => "ses_open_code"})

      "/session/ses_open_code/message" ->
        send(test_pid, {:request_body, "/session/ses_open_code/message", Jason.decode!(raw_body)})

        json(conn, %{
          "info" => %{"role" => "assistant", "finish" => "stop"},
          "parts" => [%{"type" => "text", "text" => "done"}]
        })
    end
  end

  defp persona(composition, prompt) do
    %{
      "schema_version" => 1,
      "id" => 7,
      "name" => "Test persona",
      "description" => nil,
      "prompt" => prompt,
      "composition" => composition,
      "tool_allowlist" => [],
      "permission_mode_id" => nil
    }
  end

  defp runner_opts(overrides \\ []) do
    Keyword.merge(
      [
        session_id: "stateagent-session",
        runner_id: "opencode",
        correlation_id: "correlation-1",
        workspace: workspace("stateagent-session"),
        base_url: "http://opencode.test",
        req_options: [plug: {Req.Test, OpenCode}],
        selections:
          RunnerSelectionPolicy.build(
            "opencode",
            %{"providerID" => "anthropic", "modelID" => "claude-sonnet"},
            nil
          )
      ],
      overrides
    )
  end

  defp workspace(session_id) do
    %Workspace{kind: :temporary, path: System.tmp_dir!(), project_id: nil, session_id: session_id}
  end

  defp json(conn, body, status \\ 200) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
