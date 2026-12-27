defmodule Stateagent.Agent.SelectionPersistenceTest do
  use Stateagent.DataCase, async: false

  alias Stateagent.Agent
  alias Stateagent.Events
  alias Stateagent.Runner.Capabilities
  alias Stateagent.Runner.Capabilities.Model
  alias Stateagent.Runner.Capabilities.PermissionMode
  alias Stateagent.Runner.Capabilities.Source
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionDefaults
  alias Stateagent.Runner.SelectionError
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Selections
  alias Stateagent.Test.SelectionNativeRunner
  alias Stateagent.Workspaces

  @model "model/selected"
  @permission "permission/guarded"

  setup do
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)

    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      response = %{
        "id" => "chatcmpl-selection",
        "object" => "chat.completion",
        "model" => "provider-raw-model",
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => %{"role" => "assistant", "content" => "Selected."}
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      }

      Stateagent.LLMStubs.respond(conn, body, response)
    end)

    :ok
  end

  test "fresh sessions persist runner-scoped requests and sources without provider values" do
    capabilities = capabilities()

    opts =
      acknowledged_opts(capabilities,
        model_id: @model,
        permission_mode_id: @permission
      )

    assert {:ok, session_id} = Agent.start_session("Remember this selection", opts)

    await_idle(session_id)

    events = Events.list_session(session_id)

    assert events
           |> Enum.map(& &1.type)
           |> Enum.take(8) == [
             "selection.requested",
             "selection.capabilities",
             "selection.validated",
             "selection.validated",
             "selection.confirmation",
             "selection.resolved",
             "workspace.resolved",
             "session.started"
           ]

    started =
      Enum.find(events, &(&1.type == "session.started"))

    assert started.payload["runner_id"] == "future"

    assert started.payload["selections"]["schema_version"] == 2
    assert started.payload["selections"]["runner_id"] == "future"

    assert started.payload["selections"]["requested"] == %{
             "model_id" => @model,
             "permission_mode_id" => @permission
           }

    assert started.payload["selections"]["effective"] == %{
             "model" => %{"id" => @model, "source" => "session_override"},
             "permission_mode" => %{
               "id" => @permission,
               "source" => "session_override"
             }
           }

    assert %{"algorithm" => "sha256", "value" => fingerprint} =
             started.payload["selections"]["semantic_fingerprint"]

    assert byte_size(fingerprint) == 64

    refute inspect(started.payload["selections"]) =~ "provider_secret"

    selection_events =
      Enum.filter(events, &String.starts_with?(&1.type, "selection."))

    assert Enum.map(selection_events, & &1.type) == [
             "selection.requested",
             "selection.capabilities",
             "selection.validated",
             "selection.validated",
             "selection.confirmation",
             "selection.resolved"
           ]

    assert Enum.map(selection_events, & &1.id) == Enum.sort(Enum.map(selection_events, & &1.id))
    assert Enum.uniq(Enum.map(selection_events, & &1.correlation_id)) |> length() == 1
    assert Enum.at(selection_events, 2).payload["kind"] == "model"
    assert Enum.at(selection_events, 3).payload["kind"] == "permission_mode"
    assert Enum.at(selection_events, 4).payload["status"] == "accepted"

    assert {:ok, folded} = Selections.fold(events)
    assert folded == started.payload["selections"]
    refute inspect(selection_events) =~ "provider_secret"

    state = :sys.get_state(Agent.whereis(session_id))
    assert state.selection_policy.model.effective.provider_value == {:provider_secret, :model}

    assert state.selection_policy.permission_mode.effective.provider_value ==
             {:provider_secret, :permission}

    close(session_id)
  end

  test "capability evidence is visible while recursively redacting secret keys" do
    {:ok, source} =
      Source.new(
        kind: :discovered,
        version: "raw-v1",
        raw: %{
          "catalog" => [%{"id" => @model}],
          "authorization" => "Bearer do-not-persist",
          "nested" => %{
            "api_key" => "also-secret",
            "region" => "us-east",
            "entries" => [
              %{"credentials" => %{"accessToken" => "nested-token"}},
              %{"cookie_value" => "nested-cookie", "safe" => "visible"}
            ]
          }
        }
      )

    capabilities = %{capabilities() | source: source}
    opts = acknowledged_opts(capabilities, model_id: @model, permission_mode_id: @permission)

    assert {:ok, session_id} = Agent.start_session("Observe evidence", opts)
    await_idle(session_id)

    event = Enum.find(Events.list_session(session_id), &(&1.type == "selection.capabilities"))
    assert event.payload["source"]["raw"]["catalog"] == [%{"id" => @model}]
    assert event.payload["source"]["raw"]["authorization"] == "[REDACTED]"

    assert event.payload["source"]["raw"]["nested"] == %{
             "api_key" => "[REDACTED]",
             "region" => "us-east",
             "entries" => [
               %{"credentials" => "[REDACTED]"},
               %{"cookie_value" => "[REDACTED]", "safe" => "visible"}
             ]
           }

    encoded = inspect(event.payload)
    refute encoded =~ "do-not-persist"
    refute encoded =~ "also-secret"
    refute encoded =~ "nested-token"
    refute encoded =~ "nested-cookie"
    refute encoded =~ "provider_secret"
    close(session_id)
  end

  test "restoration ignores changed defaults and caller overrides, then revalidates stored ids" do
    capabilities = capabilities()

    assert {:ok, _default} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/runner-default",
               permission_mode_id: "permission/runner-default"
             })

    assert {:ok, session_id} =
             Agent.start_session("Use defaults", acknowledged_opts(capabilities))

    await_idle(session_id)

    fallback_events =
      session_id
      |> Events.list_session()
      |> Enum.filter(&(&1.type == "selection.validated"))

    assert Enum.map(fallback_events, &{&1.payload["kind"], &1.payload["source"]}) == [
             {"model", "runner_default"},
             {"permission_mode", "runner_default"}
           ]

    assert Enum.all?(fallback_events, &(&1.payload["fallback"]["source"] == "runner_default"))
    close(session_id)

    assert {:ok, _changed} =
             SelectionDefaults.put_runner_default("future", %{
               model_id: "model/other",
               permission_mode_id: "permission/other"
             })

    assert {:ok, ^session_id} =
             Agent.resume_session(session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: capabilities,
               model_id: "model/other",
               permission_mode_id: "permission/other"
             )

    state = :sys.get_state(Agent.whereis(session_id))

    assert {state.selection_policy.model.effective.id, state.selection_policy.model.source} ==
             {"model/runner-default", :runner_default}

    assert {state.selection_policy.permission_mode.effective.id,
            state.selection_policy.permission_mode.source} ==
             {"permission/runner-default", :runner_default}

    resumed =
      session_id
      |> Events.list_session()
      |> Enum.reverse()
      |> Enum.find(&(&1.type == "session.started"))

    assert resumed.payload["resumed"]

    assert resumed.payload["selections"]["effective"]["model"] == %{
             "id" => "model/runner-default",
             "source" => "runner_default"
           }

    close(session_id)
  end

  test "restoration fails before starting a child when a requested model disappeared" do
    capabilities = capabilities()

    assert {:ok, session_id} =
             Agent.start_session(
               "Keep this model",
               acknowledged_opts(capabilities,
                 model_id: @model,
                 permission_mode_id: @permission
               )
             )

    await_idle(session_id)
    close(session_id)

    workspace_resolutions =
      session_id
      |> Events.list_session()
      |> Enum.count(&(&1.type == "workspace.resolved"))

    missing = %{capabilities | models: Enum.reject(capabilities.models, &(&1.id == @model))}

    assert {:error,
            %SelectionError{code: :unsupported_selection, requested: @model, available: available}} =
             Agent.resume_session(session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: missing
             )

    assert "model/runner-default" in available
    refute Agent.alive?(session_id)

    assert session_id
           |> Events.list_session()
           |> Enum.count(&(&1.type == "workspace.resolved")) == workspace_resolutions
  end

  test "stale capability rejection is ordered and durable without starting a workspace" do
    session_id = Agent.generate_session_id()
    stale = Capabilities.mark_stale(capabilities(), :refresh_failed)

    assert {:error, %SelectionError{code: :capabilities_stale}} =
             Agent.start_session("Do not use stale choices",
               session_id: session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: stale,
               model_id: @model,
               permission_mode_id: @permission
             )

    events = Events.list_session(session_id)

    assert Enum.map(events, & &1.type) == [
             "selection.requested",
             "selection.capabilities",
             "selection.validated",
             "selection.rejected"
           ]

    assert Enum.at(events, 2).payload["error"]["code"] == "capabilities_stale"
    assert List.last(events).payload["error"]["code"] == "capabilities_stale"
    refute Enum.any?(events, &(&1.type == "workspace.resolved"))
  end

  test "an unsupported permission rejects after model validation and before provider work" do
    session_id = Agent.generate_session_id()

    assert {:error,
            %SelectionError{
              code: :unsupported_selection,
              kind: :permission_mode,
              requested: "permission/not-supported"
            }} =
             Agent.start_session("Do not broaden access",
               session_id: session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: capabilities(),
               model_id: @model,
               permission_mode_id: "permission/not-supported"
             )

    events = Events.list_session(session_id)

    assert Enum.map(events, & &1.type) == [
             "selection.requested",
             "selection.capabilities",
             "selection.validated",
             "selection.validated",
             "selection.rejected"
           ]

    assert Enum.at(events, 2).payload == %{
             "effective_id" => @model,
             "fallback" => nil,
             "kind" => "model",
             "requested" => %{"id" => @model, "source" => "session_override"},
             "schema_version" => 1,
             "source" => "session_override",
             "status" => "accepted"
           }

    permission_validation = Enum.at(events, 3)
    assert permission_validation.payload["kind"] == "permission_mode"
    assert permission_validation.payload["status"] == "rejected"
    assert permission_validation.payload["error"]["code"] == "unsupported_selection"
    assert_rejected_before_workspace(session_id, "validation")
    refute Agent.alive?(session_id)
  end

  test "restoration rejects an unchanged public id whose provider mapping changed" do
    capabilities = capabilities()

    assert {:ok, session_id} =
             Agent.start_session(
               "Keep the exact mapping",
               acknowledged_opts(capabilities,
                 model_id: @model,
                 permission_mode_id: @permission
               )
             )

    await_idle(session_id)
    close(session_id)

    prior_workspace_events =
      session_id
      |> Events.list_session()
      |> Enum.count(&(&1.type == "workspace.resolved"))

    changed_models =
      Enum.map(capabilities.models, fn
        %{id: @model} = model -> %{model | provider_value: {:provider_secret, :remapped}}
        model -> model
      end)

    changed = %{capabilities | models: changed_models}

    assert {:error, {:selection_semantics_changed, _stored, _current}} =
             Agent.resume_session(session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: changed
             )

    refute Agent.alive?(session_id)

    assert session_id
           |> Events.list_session()
           |> Enum.count(&(&1.type == "workspace.resolved")) == prior_workspace_events
  end

  test "version-pinned Claude public ids persist and restore without collapsing to aliases" do
    pinned_id = "claude-opus-4-8"
    capabilities = claude_capabilities(pinned_id)

    assert {:ok, session_id} =
             Agent.start_session("Keep the pinned Claude release",
               runner: SelectionNativeRunner,
               selection_capabilities: capabilities,
               model_id: pinned_id
             )

    await_idle(session_id)
    close(session_id)

    first_started =
      session_id
      |> Events.list_session()
      |> Enum.find(&(&1.type == "session.started"))

    assert first_started.payload["selections"]["requested"]["model_id"] == pinned_id
    assert first_started.payload["selections"]["effective"]["model"]["id"] == pinned_id
    refute first_started.payload["selections"]["requested"]["model_id"] == "opus"

    assert {:ok, ^session_id} =
             Agent.resume_session(session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: capabilities
             )

    state = :sys.get_state(Agent.whereis(session_id))
    assert state.selection_policy.model.effective.id == pinned_id
    assert state.selection_policy.model.effective.provider_value == pinned_id
    assert state.selection_policy.model.source == :session_override

    close(session_id)
  end

  test "fresh launch fails before workspace resolution when the public preview changed" do
    session_id = Agent.generate_session_id()

    assert {:error, {:selection_preview_changed, %{"schema_version" => 1}, actual}} =
             Agent.start_session("Do not drift",
               session_id: session_id,
               runner: SelectionNativeRunner,
               selection_capabilities: capabilities(),
               model_id: @model,
               permission_mode_id: @permission,
               expected_selections: %{"schema_version" => 1}
             )

    assert actual["runner_id"] == "future"
    assert actual["effective"]["permission_mode"]["id"] == @permission
    assert_rejected_before_workspace(session_id, "preview")
    refute Agent.alive?(session_id)
  end

  test "direct broad launches require an exact acknowledgement and accept the bound context" do
    capabilities = capabilities()
    session_id = Agent.generate_session_id()

    base_opts = [
      session_id: session_id,
      runner: SelectionNativeRunner,
      selection_capabilities: capabilities,
      model_id: @model,
      permission_mode_id: @permission
    ]

    assert {:error, {:permission_acknowledgement_required, acknowledgement}} =
             Agent.start_session("Do not bypass confirmation", base_opts)

    assert acknowledgement["runner_id"] == "future"
    assert acknowledgement["permission_mode_id"] == @permission
    assert_rejected_before_workspace(session_id, "confirmation")

    assert {:ok, ^session_id} =
             Agent.start_session(
               "Acknowledged",
               Keyword.put(base_opts, :permission_acknowledgement, acknowledgement)
             )

    await_idle(session_id)
    close(session_id)
  end

  test "same ids with changed provider mappings or permission semantics fail before workspace" do
    original = capabilities()
    opts = acknowledged_opts(original, model_id: @model, permission_mode_id: @permission)
    session_id = Keyword.fetch!(opts, :session_id)

    {:ok, requested} =
      RequestedSelections.new(model_id: @model, permission_mode_id: @permission)

    {:ok, preview} =
      SelectionPolicy.resolve(SelectionNativeRunner, requested, capabilities: original)

    expected = SelectionPolicy.to_event_payload(preview)

    changed =
      original
      |> Map.update!(:models, fn models ->
        Enum.map(models, fn
          %{id: @model} = model -> %{model | provider_value: {:new_secret_mapping, :model}}
          model -> model
        end)
      end)
      |> Map.update!(:permission_modes, fn modes ->
        Enum.map(modes, fn
          %{id: @permission} = mode -> %{mode | commands: :allowed, confirmation: :none}
          mode -> mode
        end)
      end)

    launch_opts =
      opts
      |> Keyword.put(:selection_capabilities, changed)
      |> Keyword.put(:expected_selections, expected)

    assert {:error, {:selection_preview_changed, _expected, actual}} =
             Agent.start_session("Reject semantic drift", launch_opts)

    refute inspect(actual) =~ "new_secret_mapping"
    assert_rejected_before_workspace(session_id, "preview")
    refute File.exists?(Path.join(Stateagent.Repository.temporary_root(), session_id))
  end

  test "acknowledgement cannot be rebound from one broad mode or project to another" do
    original = capabilities()
    opts = acknowledged_opts(original, model_id: @model, permission_mode_id: @permission)

    changed_modes =
      Enum.map(original.permission_modes, fn
        %{id: @permission} = mode -> %{mode | network: :allowed}
        mode -> mode
      end)

    changed = %{original | permission_modes: changed_modes}

    assert {:error, {:permission_acknowledgement_invalid, _context}} =
             Agent.start_session(
               "Reject broad-mode drift",
               Keyword.put(opts, :selection_capabilities, changed)
             )

    assert_rejected_before_workspace(Keyword.fetch!(opts, :session_id), "confirmation")

    root_a = temp_project("ack-project-a")
    root_b = temp_project("ack-project-b")
    {:ok, project_a} = Stateagent.Projects.create_project(%{name: "Ack A", folder_path: root_a})
    {:ok, project_b} = Stateagent.Projects.create_project(%{name: "Ack B", folder_path: root_b})

    project_opts =
      acknowledged_opts(original,
        model_id: @model,
        permission_mode_id: @permission,
        project_id: project_a.id
      )

    project_opts =
      project_opts
      |> Keyword.delete(:project_id)
      |> Keyword.put(:project_id, project_b.id)

    assert {:error, {:permission_acknowledgement_invalid, _context}} =
             Agent.start_session("Reject project drift", project_opts)

    assert_rejected_before_workspace(Keyword.fetch!(project_opts, :session_id), "confirmation")
  end

  test "project directory is identical during preview and fresh launch discovery" do
    root = temp_project("selection-directory")
    {:ok, project} = Stateagent.Projects.create_project(%{name: "Directory", folder_path: root})
    capabilities = capabilities()

    opts =
      acknowledged_opts(capabilities,
        model_id: @model,
        permission_mode_id: @permission,
        project_id: project.id,
        capability_test_pid: self()
      )

    assert_receive {:selection_capability_opts, preview_opts}
    assert preview_opts[:directory] == project.folder_path
    assert preview_opts[:workspace].path == project.folder_path

    assert {:ok, session_id} = Agent.start_session("Same target", opts)
    assert_receive {:selection_capability_opts, launch_opts}
    assert launch_opts[:directory] == project.folder_path
    assert launch_opts[:workspace].path == project.folder_path

    await_idle(session_id)
    close(session_id)
  end

  defp close(session_id) do
    pid = Agent.whereis(session_id)
    ref = Process.monitor(pid)
    assert :ok = Agent.close(session_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp await_idle(session_id, attempts \\ 400) do
    pid = Agent.whereis(session_id)
    assert is_pid(pid)

    if :sys.get_state(pid).task == nil do
      :ok
    else
      assert attempts > 0

      receive do
      after
        5 -> :ok
      end

      await_idle(session_id, attempts - 1)
    end
  end

  defp capabilities do
    {:ok, source} = Source.new(kind: :curated, version: "session-selection-v1")

    models =
      for id <- [@model, "model/runner-default", "model/other"] do
        {:ok, model} =
          Model.new(
            id: id,
            label: id,
            provider_value: if(id == @model, do: {:provider_secret, :model}, else: id)
          )

        model
      end

    permission_modes =
      for id <- [@permission, "permission/runner-default", "permission/other"] do
        {:ok, permission} =
          PermissionMode.new(
            id: id,
            label: id,
            description: "Guarded provider mode",
            provider_value: if(id == @permission, do: {:provider_secret, :permission}, else: id),
            filesystem: :provider_managed,
            commands: :prompt,
            network: :provider_managed,
            confirmation: :required
          )

        permission
      end

    {:ok, capabilities} =
      Capabilities.new(
        runner_id: "future",
        provider_id: "future-provider",
        availability: :available,
        source: source,
        models: models,
        permission_modes: permission_modes
      )

    capabilities
  end

  defp claude_capabilities(pinned_id) do
    {:ok, source} = Source.new(kind: :curated, version: "claude-pinned-test-v1")

    {:ok, model} =
      Model.new(
        id: pinned_id,
        label: "Claude Opus 4.8 — pinned (#{pinned_id})",
        provider_value: pinned_id,
        metadata: %{selection_kind: :pinned_version, stability: :pinned}
      )

    {:ok, capabilities} =
      Capabilities.new(
        runner_id: "future",
        provider_id: "anthropic",
        availability: :available,
        source: source,
        models: [model],
        permission_modes: [],
        metadata: %{
          nil_selection_compatibility: %{permission_mode: :provider_owned}
        }
      )

    capabilities
  end

  defp acknowledged_opts(capabilities, opts \\ []) do
    session_id = Keyword.get_lazy(opts, :session_id, &Agent.generate_session_id/0)
    project = Keyword.get(opts, :project_id, Keyword.get(opts, :project))
    {:ok, workspace} = Workspaces.preview_new(session_id, project)

    {:ok, requested} =
      RequestedSelections.new(
        model_id: Keyword.get(opts, :model_id),
        permission_mode_id: Keyword.get(opts, :permission_mode_id)
      )

    selection_opts =
      opts
      |> Keyword.put(:selection_capabilities, capabilities)
      |> Keyword.put(:directory, workspace.path)
      |> Keyword.put(:workspace, workspace)

    {:ok, policy} = SelectionPolicy.resolve(SelectionNativeRunner, requested, selection_opts)

    opts
    |> Keyword.put(:session_id, session_id)
    |> Keyword.put(:runner, SelectionNativeRunner)
    |> Keyword.put(:selection_capabilities, capabilities)
    |> Keyword.put(
      :permission_acknowledgement,
      SelectionPolicy.permission_acknowledgement(policy, workspace)
    )
  end

  defp assert_rejected_before_workspace(session_id, phase) do
    events = Events.list_session(session_id)
    assert List.last(events).type == "selection.rejected"
    assert List.last(events).payload["phase"] == phase
    refute Enum.any?(events, &(&1.type in ["workspace.resolved", "session.started"]))
  end

  defp temp_project(label) do
    root = Path.join(System.tmp_dir!(), "#{label}-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end
end
