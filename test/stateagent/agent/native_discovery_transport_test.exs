defmodule Stateagent.Agent.NativeDiscoveryTransportTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent
  alias Stateagent.Events
  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.Runner.Native
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Workspaces

  setup do
    previous = Application.fetch_env!(:stateagent, :llm)

    Application.put_env(
      :stateagent,
      :llm,
      previous
      |> Keyword.put(:base_url, "https://network-must-not-run.invalid/v1")
      |> Keyword.put(:plug, {Req.Test, ChatCompletions})
    )

    Req.Test.set_req_test_to_shared()

    on_exit(fn ->
      Req.Test.set_req_test_to_private()
      Application.put_env(:stateagent, :llm, previous)
    end)

    :ok
  end

  test "ordinary native Agent start and resume keep discovery on the configured Req.Test transport" do
    test_pid = self()
    model_id = ChatCompletions.default_model()
    selected_model = "accounts/test/models/native-selected"

    Req.Test.stub(ChatCompletions, fn conn ->
      send(test_pid, {:configured_transport_request, conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"GET", "/v1/models"} ->
          Req.Test.json(conn, %{"data" => [%{"id" => model_id}, %{"id" => selected_model}]})

        {"POST", "/v1/chat/completions"} ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(raw)
          send(test_pid, {:chat_model, body["model"]})

          Stateagent.LLMStubs.respond(conn, body, %{
            "choices" => [
              %{
                "index" => 0,
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => "stubbed"}
              }
            ]
          })
      end
    end)

    session_id = Agent.generate_session_id()
    {:ok, target} = Workspaces.preview_new(session_id)
    {:ok, capabilities} = Native.capabilities(directory: target.path, workspace: target)
    {:ok, requested} = RequestedSelections.new(model_id: selected_model)

    {:ok, policy} =
      SelectionPolicy.resolve(Native, requested,
        capabilities: capabilities,
        directory: target.path,
        workspace: target
      )

    acknowledgement = SelectionPolicy.permission_acknowledgement(policy, target)
    :ok = Events.subscribe_session(session_id)

    assert {:ok, ^session_id} =
             Agent.start_session("Use only the test transport",
               session_id: session_id,
               model_id: selected_model,
               permission_acknowledgement: acknowledgement
             )

    assert_turn_completed(session_id)
    await_idle(session_id)
    assert :ok = Agent.send_message(session_id, "Continue on the selected model")
    assert_turn_completed(session_id)
    await_idle(session_id)
    close(session_id)

    assert {:ok, ^session_id} = Agent.resume_session(session_id)
    assert :ok = Agent.send_message(session_id, "Restore the selected model")
    assert_turn_completed(session_id)
    await_idle(session_id)
    close(session_id)

    requests = drain_transport_requests([])

    # One additional bounded admission-time read builds the immutable
    # delegation catalog; continuation and restoration do not refresh it.
    assert Enum.count(requests, &(&1 == {"GET", "/v1/models"})) == 4
    assert Enum.count(requests, &(&1 == {"POST", "/v1/chat/completions"})) == 3
    assert_receive {:chat_model, ^selected_model}
    assert_receive {:chat_model, ^selected_model}
    assert_receive {:chat_model, ^selected_model}
  end

  test "native rejects a competing legacy model before API launch" do
    model_id = ChatCompletions.default_model()

    Req.Test.stub(ChatCompletions, fn conn ->
      Req.Test.json(conn, %{"data" => [%{"id" => model_id}]})
    end)

    session_id = Agent.generate_session_id()
    {:ok, target} = Workspaces.preview_new(session_id)
    {:ok, capabilities} = Native.capabilities(directory: target.path, workspace: target)
    {:ok, requested} = RequestedSelections.new(model_id: model_id)
    {:ok, policy} = SelectionPolicy.resolve(Native, requested, capabilities: capabilities)

    assert {:error, {:selection_option_conflict, "native", :model, ^model_id, "ambient/model"}} =
             Native.first_turn("do not launch",
               session_id: session_id,
               runner_id: "native",
               workspace: target,
               selections: policy,
               on_permission: fn _request -> :deny end,
               model: "ambient/model"
             )

    assert [%{type: "error", payload: %{"reason" => "selection_policy_rejected"}}] =
             Events.list_session(session_id)
  end

  test "native requires the harness permission gate before API launch" do
    model_id = ChatCompletions.default_model()

    Req.Test.stub(ChatCompletions, fn conn ->
      Req.Test.json(conn, %{"data" => [%{"id" => model_id}]})
    end)

    session_id = Agent.generate_session_id()
    {:ok, target} = Workspaces.preview_new(session_id)
    {:ok, capabilities} = Native.capabilities(directory: target.path, workspace: target)
    {:ok, requested} = RequestedSelections.new(model_id: model_id)
    {:ok, policy} = SelectionPolicy.resolve(Native, requested, capabilities: capabilities)

    assert {:error, {:selection_permission_enforcement_missing, "native", :operator_approval}} =
             Native.first_turn("do not launch",
               session_id: session_id,
               runner_id: "native",
               workspace: target,
               selections: policy
             )

    assert [%{type: "error", payload: %{"reason" => "selection_policy_rejected"}}] =
             Events.list_session(session_id)
  end

  defp assert_turn_completed(session_id) do
    receive do
      {:stateagent_event, %{session_id: ^session_id, type: "turn.completed"}} -> :ok
      {:stateagent_event, %{session_id: ^session_id}} -> assert_turn_completed(session_id)
    after
      5_000 -> flunk("native session did not complete its stubbed turn")
    end
  end

  defp close(session_id) do
    pid = Agent.whereis(session_id)
    ref = Process.monitor(pid)
    assert :ok = Agent.close(session_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp await_idle(session_id) do
    pid = Agent.whereis(session_id)

    case :sys.get_state(pid).task do
      nil ->
        :ok

      %Task{pid: task_pid} ->
        ref = Process.monitor(task_pid)
        assert_receive {:DOWN, ^ref, :process, ^task_pid, _reason}, 5_000
        await_idle(session_id)
    end
  end

  defp drain_transport_requests(acc) do
    receive do
      {:configured_transport_request, method, path} ->
        drain_transport_requests([{method, path} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
