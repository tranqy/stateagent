defmodule StateagentWeb.Observatory.SessionsLiveTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

  import Phoenix.LiveViewTest
  import Stateagent.EventsFixtures

  alias Stateagent.Agent
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Projects
  alias Stateagent.Runner.Catalog
  alias Stateagent.Runner.RequestedSelections
  alias Stateagent.Runner.SelectionDefaults
  alias Stateagent.Runner.SelectionPolicy
  alias Stateagent.Selections
  alias Stateagent.Test.ObservatoryCapabilityCatalog
  alias Stateagent.Workspaces

  setup do
    previous_loader = Application.get_env(:stateagent, :observatory_capability_loader)
    previous_test_config = Application.get_env(:stateagent, :observatory_capability_test)

    Application.put_env(
      :stateagent,
      :observatory_capability_loader,
      ObservatoryCapabilityCatalog
    )

    Application.put_env(:stateagent, :observatory_capability_test, %{
      owner: self(),
      results: %{}
    })

    on_exit(fn ->
      restore_env(:observatory_capability_loader, previous_loader)
      restore_env(:observatory_capability_test, previous_test_config)
    end)

    :ok
  end

  test "lists sessions with their derived state", %{conn: conn} do
    ended = seed_completed_session()
    errored = seed_error_session()
    idle = seed_idle_session()
    running = seed_running_session()

    {:ok, view, _html} = live(conn, ~p"/observatory")

    assert has_element?(view, "#session-#{ended}", "ended")
    assert has_element?(view, "#session-#{errored}", "error")
    assert has_element?(view, "#session-#{running}", "running")

    # Log-idle but no live process: rendered stale, not invitingly idle.
    assert has_element?(view, "#session-#{idle}", "stale")
    refute has_element?(view, "#session-#{idle}", "idle")

    # Link into the session detail page.
    assert has_element?(view, "#session-#{ended} a[href='/observatory/session/#{ended}']")
  end

  test "shows event counts and summed token usage", %{conn: conn} do
    session_id = seed_completed_session()

    {:ok, view, _html} = live(conn, ~p"/observatory")

    assert has_element?(view, "#session-#{session_id}", "930 / 82")
    assert has_element?(view, "#session-#{session_id}", "10")
  end

  test "new sessions appear live via the firehose", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/observatory")
    assert html =~ "No sessions yet"
    assert has_element?(view, "#no-sessions")

    session_id = seed_running_session()

    assert has_element?(view, "#session-#{session_id}", "running")
    refute has_element?(view, "#no-sessions")
  end

  test "session state updates live", %{conn: conn} do
    session_id = seed_running_session()

    {:ok, view, _html} = live(conn, ~p"/observatory")
    assert has_element?(view, "#session-#{session_id}", "running")

    {:ok, _} = Events.emit(session_id, "session.ended", %{"stop_reason" => "closed"})

    assert has_element?(view, "#session-#{session_id}", "ended")
  end

  test "shows OpenCode server ownership and only offers Stop for app-owned processes", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/observatory")

    send(
      view.pid,
      {:opencode_server, %{state: :owned, url: "http://127.0.0.1:4096", pid: 12_345}}
    )

    assert has_element?(view, "#opencode-server", "managed by Stateagent")
    assert has_element?(view, "#opencode-server", "PID 12345")
    assert has_element?(view, "#stop-opencode-server")
    refute has_element?(view, "#start-opencode-server")

    send(
      view.pid,
      {:opencode_server, %{state: :external, url: "http://127.0.0.1:4096", pid: nil}}
    )

    assert has_element?(view, "#opencode-server", "running · external")
    refute has_element?(view, "#stop-opencode-server")

    send(
      view.pid,
      {:opencode_server, %{state: :stopped, url: "http://127.0.0.1:4096", pid: nil}}
    )

    assert has_element?(view, "#start-opencode-server")
  end

  describe "new session form" do
    setup do
      # Sessions started from the form run their loop in a task outside the
      # test's $callers chain, so the Req stub must be shared.
      Req.Test.set_req_test_to_shared()
      on_exit(fn -> Req.Test.set_req_test_to_private() end)
      :ok
    end

    test "offers bounded file mentions only for the selected persisted project", %{conn: conn} do
      folder = Path.join(System.tmp_dir!(), "mention-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(Path.join(folder, "lib"))
      File.write!(Path.join(folder, "lib/alpha.ex"), "contents are not part of autocomplete")
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Mentions", folder_path: folder})

      {:ok, view, _html} = live_observatory(conn)
      assert has_element?(view, "#new-session-file-composer[phx-hook]")
      assert has_element?(view, "#new-session-prompt")
      refute has_element?(view, "#new-session-file-mentions")

      render_hook(view, "file_mention_query", %{
        "composer" => "new-session",
        "authority" => Integer.to_string(project.id),
        "query" => "alpha",
        "generation" => 1
      })

      refute has_element?(view, "#new-session-file-mentions")

      change_project(view, "native", project.id)

      render_hook(view, "file_mention_query", %{
        "composer" => "new-session",
        "authority" => Integer.to_string(project.id),
        "query" => "alpha",
        "generation" => 2
      })

      assert has_element?(view, "#new-session-file-mentions")
      assert has_element?(view, "#new-session-file-chooser", "Browse all project files")
      render_async(view)

      assert has_element?(
               view,
               "#new-session-file-results [data-file-mention-path='lib/alpha.ex']"
             )

      render_hook(view, "file_mention_browse", %{
        "composer" => "new-session",
        "authority" => Integer.to_string(project.id),
        "query" => "alpha",
        "generation" => 3
      })

      render_async(view)
      assert has_element?(view, "#new-session-file-mentions[data-file-mention-mode=browse]")
      assert has_element?(view, "#new-session-file-chooser", "Browse all project files")

      change_project(view, "native", "temporary")
      refute has_element?(view, "#new-session-file-mentions")
    end

    test "starts a supervised session and navigates to it", %{conn: conn} do
      stub_stop_llm("hi")

      {:ok, view, _html} = live_observatory(conn)
      assert has_element?(view, "#new-session-form")
      confirm_permission(view, "native")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Say hi",
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to

      # Wait for the session to finish so it does not outlive the sandbox.
      await_session(session_id)

      events = Events.list_session(session_id)
      resolved = Enum.find(events, &(&1.type == "workspace.resolved"))
      started = Enum.find(events, &(&1.type == "session.started"))
      assert resolved
      assert started.payload["prompt"] == "Say hi"
      assert List.last(events).type == "session.ended"

      # With the system textarea left empty, the loop applied the assembled
      # default — visible verbatim in the llm.request raw payload.
      request = Enum.find(events, &(&1.type == "llm.request"))
      assert [%{"role" => "system", "content" => system} | _] = request.payload["raw"]["messages"]
      assert system =~ "You are stateagent"
    end

    test "selects and persists native summary context with stable form selectors", %{conn: conn} do
      stub_stop_llm("hi")

      {:ok, view, _html} = live_observatory(conn)
      assert has_element?(view, "#context-strategy-selector")

      assert has_element?(
               view,
               "#new-session-context-strategy option[value='summary_working_memory']"
             )

      assert has_element?(
               view,
               "#new-session-context-strategy[aria-describedby='context-strategy-help']"
             )

      assert has_element?(view, "#context-strategy-help[data-runner='native']")

      confirm_permission(view, "native")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Compile this context",
                   "context_strategy" => "summary_working_memory",
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      await_session(session_id)

      events = Events.list_session(session_id)
      started = Enum.find(events, &(&1.type == "session.started"))
      assert started.payload["context_strategy"] == "summary_working_memory"
      assert Enum.any?(events, &(&1.type == "context.strategy.selected"))
      assert Enum.any?(events, &(&1.type == "context.integration.failed"))
    end

    test "external runner limits context strategy and restores the native draft", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "context_strategy"],
        "new_session" => %{
          "runner" => "native",
          "context_strategy" => "summary_working_memory"
        }
      })

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "runner"],
        "new_session" => %{
          "runner" => "claude",
          "context_strategy" => "summary_working_memory"
        }
      })

      render_async(view)

      assert has_element?(
               view,
               "#new-session-context-strategy option[value='full_conversation'][selected]"
             )

      refute has_element?(
               view,
               "#new-session-context-strategy option[value='summary_working_memory']"
             )

      assert has_element?(view, "#context-strategy-help[data-runner='claude']", "Claude")

      refute has_element?(
               view,
               "#context-strategy-help[data-runner='claude']",
               "compiling bounded native-runner input"
             )

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "runner"],
        "new_session" => %{
          "runner" => "native",
          "context_strategy" => "full_conversation"
        }
      })

      render_async(view)

      assert has_element?(
               view,
               "#new-session-context-strategy option[value='summary_working_memory'][selected]"
             )

      assert has_element?(view, "#context-strategy-help[data-runner='native']")
    end

    test "redirected session keeps its prompt through completion and remount", %{conn: conn} do
      test_pid = self()

      Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        send(test_pid, {:prompt_turn_started, self()})

        receive do
          :complete ->
            Stateagent.LLMStubs.respond(conn, body, %{
              "choices" => [
                %{
                  "index" => 0,
                  "finish_reason" => "stop",
                  "message" => %{"role" => "assistant", "content" => "Finished."}
                }
              ]
            })
        end
      end)

      {:ok, form_view, _html} = live_observatory(conn)
      confirm_permission(form_view, "native")

      redirect =
        form_view
        |> form("#new-session-form", %{
          "new_session" => %{
            "prompt" => "Prompt remains visible",
            "permission_mode_confirmation" => "true"
          }
        })
        |> render_submit()

      assert {:error, {:live_redirect, %{to: "/observatory/session/" <> session_id}}} = redirect
      assert {:ok, detail_view, _html} = follow_redirect(redirect, conn)
      assert has_element?(detail_view, "#session-prompt", "Prompt remains visible")
      assert_receive {:prompt_turn_started, llm_pid}, 5_000

      send(llm_pid, :complete)
      await_session(session_id)

      assert has_element?(detail_view, "#session-prompt", "Prompt remains visible")
      assert has_element?(detail_view, "#transcript", "Finished.")

      {:ok, remounted_view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(remounted_view, "#session-prompt", "Prompt remains visible")
      assert has_element?(remounted_view, "#transcript", "Finished.")
    end

    test "loads a runner-scoped catalog asynchronously and shows its effective default", %{
      conn: conn
    } do
      capabilities = ObservatoryCapabilityCatalog.available("native")

      put_capability_results(%{"native" => {:block, {:ok, capabilities}}})

      {:ok, view, _html} = live(conn, ~p"/observatory")
      assert_receive {:capability_requested, "native", task, opts}
      assert opts[:directory] == opts[:workspace].path
      assert opts[:directory] != File.cwd!()
      assert String.starts_with?(opts[:directory], Stateagent.Repository.temporary_root())

      assert has_element?(view, "#model-capabilities-loading")
      assert has_element?(view, "#start-session-button[disabled]")

      send(task, {:capability_result, {:ok, capabilities}})
      render_async(view)
      refute_receive {:capability_requested, "native", _other_task, _other_opts}, 20

      assert has_element?(view, "#new-session-model option", "Native Default")
      assert has_element?(view, "#model-effective-selection")
      assert has_element?(view, "#model-effective-label", "Native Default")
      assert has_element?(view, "#model-selection-source", "Provider default")
      assert has_element?(view, "#permission-effective-id", "operator-approval")
      assert has_element?(view, "#permission-confirmation-panel")
      assert has_element?(view, "#start-session-button[disabled]")

      confirm_permission(view, "native")
      refute has_element?(view, "#start-session-button[disabled]")
      refute render(view) =~ "provider-value-for"
      refute render(view) =~ "secret_provider_catalog"
    end

    test "a new runner cancels the superseded probe and cannot apply its old result", %{
      conn: conn
    } do
      native = ObservatoryCapabilityCatalog.available("native")
      claude = ObservatoryCapabilityCatalog.available("claude")

      put_capability_results(%{
        "native" => {:block, {:ok, native}},
        "claude" => {:block, {:ok, claude}}
      })

      {:ok, view, _html} = live(conn, ~p"/observatory")
      assert_receive {:capability_requested, "native", native_task, _opts}
      native_ref = Process.monitor(native_task)

      change_runner(view, "claude")

      assert_receive {:DOWN, ^native_ref, :process, ^native_task, _reason}, 1_000
      assert_receive {:capability_requested, "claude", claude_task, _opts}

      send(native_task, {:capability_result, {:ok, native}})
      send(claude_task, {:capability_result, {:ok, claude}})
      render_async(view)

      assert has_element?(view, "#model-runner-label", "Claude Code")
      assert has_element?(view, "#new-session-model option[value='claude/alpha']")

      refute has_element?(
               view,
               "#new-session-model option[value='accounts/test/models/native-fast']"
             )
    end

    test "changing runners replaces the valid model choices and clears an old override", %{
      conn: conn
    } do
      {:ok, view, _html} = live_observatory(conn)

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "runner"],
        "new_session" => %{
          "prompt" => "",
          "runner" => "claude",
          "model_id" => hd(default_model_ids("native")),
          "system" => "",
          "project_id" => "temporary"
        }
      })

      render_async(view)

      assert has_element?(view, "#model-runner-label", "Claude Code")
      assert has_element?(view, "#new-session-model option[value='claude/alpha']")

      refute has_element?(
               view,
               "#new-session-model option[value='accounts/test/models/native-fast']"
             )

      assert has_element?(view, "#model-selection-source", "Provider default")
    end

    test "Claude groups moving aliases and pinned versions while preserving exact selection ids",
         %{
           conn: conn
         } do
      capabilities =
        ObservatoryCapabilityCatalog.available("claude",
          model_ids: ["sonnet", "claude-sonnet-5", "claude-opus-4-8"],
          default_model_id: "sonnet",
          model_metadata: %{
            "sonnet" => %{selection_kind: :moving_alias, stability: :moving},
            "claude-sonnet-5" => %{selection_kind: :pinned_version, stability: :pinned},
            "claude-opus-4-8" => %{selection_kind: :pinned_version, stability: :pinned}
          }
        )

      put_capability_results(%{"claude" => {:ok, capabilities}})

      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "claude")
      render_async(view)

      assert has_element?(view, "#new-session-model optgroup[label='Latest aliases']")
      assert has_element?(view, "#new-session-model optgroup[label='Pinned versions']")
      assert has_element?(view, "#new-session-model option[value='sonnet']")
      assert has_element?(view, "#new-session-model option[value='claude-sonnet-5']")
      assert has_element?(view, "#new-session-model option[value='claude-opus-4-8']")
      assert has_element?(view, "#model-effective-kind", "Latest alias")
      assert has_element?(view, "#model-effective-kind", "may advance")

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "model_id"],
        "new_session" => %{
          "prompt" => "",
          "runner" => "claude",
          "model_id" => "claude-opus-4-8",
          "permission_mode_id" => "plan",
          "system" => "",
          "project_id" => "temporary"
        }
      })

      assert has_element?(view, "#model-effective-id", "claude-opus-4-8")
      assert has_element?(view, "#model-effective-kind", "Pinned version")
      assert has_element?(view, "#model-effective-kind", "exact model release stays fixed")
      assert has_element?(view, "#model-selection-source", "Session override")
      refute render(view) =~ "provider-value-for-claude-opus-4-8"
    end

    test "shows only runner-scoped permission modes and neutral consequences", %{conn: conn} do
      {:ok, view, html} = live_observatory(conn)

      assert has_element?(view, "#permission-chooser")
      assert has_element?(view, "#permission-runner-label", "Native")
      assert has_element?(view, "#new-session-permission-mode option[value='operator-approval']")
      refute has_element?(view, "#new-session-permission-mode option[value='plan']")
      assert has_element?(view, "#permission-effective-id", "operator-approval")
      assert has_element?(view, "#permission-filesystem", "beyond the workspace")
      assert has_element?(view, "#permission-commands", "request approval")
      assert has_element?(view, "#permission-network", "request approval")
      assert has_element?(view, "#permission-selection-source", "Provider default")
      refute html =~ "permission-value-for"
      refute html =~ "secret_provider_catalog"
    end

    test "safe modes need no confirmation while broader modes reset and gate launch", %{
      conn: conn
    } do
      {:ok, view, _html} = live_observatory(conn)
      confirm_permission(view, "native")
      refute has_element?(view, "#start-session-button[disabled]")

      change_runner(view, "claude")
      render_async(view)

      assert has_element?(view, "#permission-runner-label", "Claude Code")
      assert has_element?(view, "#new-session-permission-mode option[value='plan']")
      assert has_element?(view, "#new-session-permission-mode option[value='accept-edits']")
      refute has_element?(view, "#new-session-permission-mode option[value='operator-approval']")
      assert has_element?(view, "#permission-effective-id", "plan")
      refute has_element?(view, "#permission-confirmation-panel")
      refute has_element?(view, "#start-session-button[disabled]")

      change_permission(view, "claude", "accept-edits", "true")

      assert has_element?(view, "#permission-effective-id", "accept-edits")
      assert has_element?(view, "#permission-confirmation-panel")
      refute has_element?(view, "#permission-mode-confirmation[checked]")
      assert has_element?(view, "#start-session-button[disabled]")

      confirm_permission(view, "claude", "accept-edits")
      assert has_element?(view, "#permission-mode-confirmation[checked]")
      refute has_element?(view, "#start-session-button[disabled]")

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "model_id"],
        "new_session" => %{
          "prompt" => "",
          "runner" => "claude",
          "model_id" => "claude/beta",
          "permission_mode_id" => "accept-edits",
          "permission_mode_confirmation" => "true",
          "system" => "",
          "project_id" => "temporary"
        }
      })

      refute has_element?(view, "#permission-mode-confirmation[checked]")
      assert has_element?(view, "#start-session-button[disabled]")

      change_permission(view, "claude", "plan", "true")
      refute has_element?(view, "#permission-confirmation-panel")
      refute has_element?(view, "#start-session-button[disabled]")
    end

    test "OpenCode exposes only its provider-managed permission mode", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "opencode")
      render_async(view)

      assert has_element?(view, "#permission-runner-label", "OpenCode")
      assert has_element?(view, "#new-session-permission-mode option[value='provider-managed']")
      refute has_element?(view, "#new-session-permission-mode option[value='operator-approval']")
      refute has_element?(view, "#new-session-permission-mode option[value='accept-edits']")
      assert has_element?(view, "#permission-filesystem", "runner's own policy")
      assert has_element?(view, "#permission-commands", "runner's own policy")
      assert has_element?(view, "#permission-network", "runner's own policy")
      refute has_element?(view, "#permission-confirmation-panel")
      refute has_element?(view, "#start-session-button[disabled]")
    end

    test "project changes refresh Claude and OpenCode with the canonical project directory", %{
      conn: conn
    } do
      folder = Path.join(System.tmp_dir!(), "picker-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Picker project", folder_path: folder})

      {:ok, view, _html} = live_observatory(conn)

      change_runner(view, "claude")
      render_async(view)
      assert_receive {:capability_requested, "claude", _task, _temporary_opts}
      change_project(view, "claude", project.id)

      assert_receive {:capability_requested, "claude", _task, claude_opts}
      assert claude_opts[:directory] == project.folder_path
      assert claude_opts[:workspace].path == project.folder_path
      render_async(view)

      change_runner(view, "opencode")
      render_async(view)
      assert_receive {:capability_requested, "opencode", _task, _temporary_opts}
      change_project(view, "opencode", project.id)

      assert_receive {:capability_requested, "opencode", _task, opencode_opts}
      assert opencode_opts[:directory] == project.folder_path
      assert opencode_opts[:workspace].path == project.folder_path
      render_async(view)
    end

    test "broad acknowledgement resets on project, refresh, and default fingerprint drift", %{
      conn: conn
    } do
      assert {:ok, _default} =
               SelectionDefaults.put_runner_default("codex", %{
                 permission_mode_id: "workspace-write"
               })

      folder = Path.join(System.tmp_dir!(), "ack-reset-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Ack reset", folder_path: folder})

      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "codex")
      render_async(view)
      confirm_permission(view, "codex")
      assert has_element?(view, "#permission-mode-confirmation[checked]")

      change_project(view, "codex", project.id)
      refute has_element?(view, "#permission-mode-confirmation[checked]")
      assert has_element?(view, "#start-session-button[disabled]")

      confirm_permission(view, "codex", "", project_id: project.id)
      assert has_element?(view, "#permission-mode-confirmation[checked]")

      view |> element("#refresh-permission-capabilities") |> render_click()
      render_async(view)
      refute has_element?(view, "#permission-mode-confirmation[checked]")

      confirm_permission(view, "codex", "", project_id: project.id)

      assert {:ok, _default} =
               SelectionDefaults.put_runner_default("codex", %{
                 permission_mode_id: "unrestricted"
               })

      html =
        view
        |> form("#new-session-form", %{
          "new_session" => %{
            "prompt" => "Do not rebind",
            "runner" => "codex",
            "project_id" => Integer.to_string(project.id),
            "permission_mode_confirmation" => "true"
          }
        })
        |> render_submit()

      assert html =~ "confirmed permission context changed"
    end

    test "a broader-mode acknowledgement is bound to the server-verified operator", %{
      conn: conn
    } do
      # Mount without the auth hook's operator stamp (a socket that never
      # passed the :require_operator pipeline): even a fully checked
      # confirmation must be rejected at submission time.
      {:ok, view, _html} =
        live_isolated(conn, StateagentWeb.Observatory.SessionsLive, session: %{})

      confirm_permission(view, "native")
      render_async(view)

      html =
        view
        |> form("#new-session-form", %{
          "new_session" => %{
            "prompt" => "Unverified operator",
            "permission_mode_confirmation" => "true"
          }
        })
        |> render_submit()

      assert html =~ "confirmed permission context changed"
      assert has_element?(view, "#no-sessions")
    end

    test "submit rejects confirmation bypasses and unsupported permission ids", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)

      render_submit(view, "start_session", %{
        "new_session" => %{
          "prompt" => "Do work",
          "runner" => "native",
          "permission_mode_id" => "operator-approval",
          "permission_mode_confirmation" => "false",
          "project_id" => "temporary"
        }
      })

      assert has_element?(view, "#flash-error", "Confirm the broader access")
      assert has_element?(view, "#no-sessions")

      render_submit(view, "start_session", %{
        "new_session" => %{
          "prompt" => "Do work",
          "runner" => "native",
          "permission_mode_id" => "native/not-supported",
          "permission_mode_confirmation" => "true",
          "project_id" => "temporary"
        }
      })

      assert has_element?(view, "#flash-error", "not a supported permission mode")
      assert has_element?(view, "#no-sessions")
    end

    test "shows a session override immediately and rejects unsupported submitted public ids", %{
      conn: conn
    } do
      {:ok, view, _html} = live_observatory(conn)
      override = "accounts/test/models/native-fast"

      render_change(view, "session_setup_changed", %{
        "_target" => ["new_session", "model_id"],
        "new_session" => %{
          "prompt" => "Do work",
          "runner" => "native",
          "model_id" => override,
          "system" => "",
          "project_id" => "temporary"
        }
      })

      assert has_element?(view, "#model-effective-id", override)
      assert has_element?(view, "#model-selection-source", "Session override")

      render_submit(view, "start_session", %{
        "new_session" => %{
          "prompt" => "Do work",
          "runner" => "native",
          "model_id" => "native/not-supported",
          "system" => "",
          "project_id" => "temporary"
        }
      })

      assert has_element?(view, "#flash-error", "not a supported model")
      assert has_element?(view, "#no-sessions")
    end

    test "stale and unavailable catalogs remain explanatory but cannot launch", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)

      put_capability_results(%{"native" => {:ok, ObservatoryCapabilityCatalog.stale("native")}})
      view |> element("#refresh-model-capabilities") |> render_click()
      render_async(view)

      assert has_element?(view, "#model-capability-notice", "stale")
      assert has_element?(view, "#permission-capability-notice", "stale")
      assert has_element?(view, "#permission-display-only")
      assert has_element?(view, "#model-display-only")
      assert has_element?(view, "#new-session-model[disabled]")
      assert has_element?(view, "#start-session-button[disabled]")

      put_capability_results(%{
        "claude" => {:ok, ObservatoryCapabilityCatalog.unavailable("claude")}
      })

      change_runner(view, "claude")
      render_async(view)

      assert has_element?(view, "#model-capability-notice", "unavailable")
      assert has_element?(view, "#permission-capability-notice", "unavailable")
      assert has_element?(view, "#start-session-button[disabled]")
    end

    test "previews the runner default before launch when no session override is set", %{
      conn: conn
    } do
      model_id = "accounts/test/models/native-fast"

      assert {:ok, _default} =
               SelectionDefaults.put_runner_default("native", %{model_id: model_id})

      {:ok, view, _html} = live_observatory(conn)

      assert has_element?(view, "#model-effective-id", model_id)
      assert has_element?(view, "#model-selection-source", "Runner default")
    end

    test "previews runner and harness permission defaults independently", %{conn: conn} do
      assert {:ok, _default} =
               SelectionDefaults.put_harness_default("claude", %{permission_mode_id: "plan"})

      assert {:ok, _default} =
               SelectionDefaults.put_runner_default("claude", %{
                 permission_mode_id: "accept-edits"
               })

      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "claude")
      render_async(view)

      assert has_element?(view, "#permission-effective-id", "accept-edits")
      assert has_element?(view, "#permission-selection-source", "Runner default")
      assert has_element?(view, "#permission-confirmation-panel")

      assert {:ok, _default} =
               SelectionDefaults.put_runner_default("claude", %{permission_mode_id: nil})

      view |> element("#refresh-permission-capabilities") |> render_click()
      render_async(view)

      assert has_element?(view, "#permission-effective-id", "plan")
      assert has_element?(view, "#permission-selection-source", "Harness default")
      refute has_element?(view, "#permission-confirmation-panel")
    end

    test "labels a curated available catalog as a fallback", %{conn: conn} do
      fallback = ObservatoryCapabilityCatalog.available("codex", source_kind: :curated)
      put_capability_results(%{"codex" => {:ok, fallback}})

      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "codex")
      render_async(view)

      assert has_element?(view, "#model-capability-source", "fallback catalog")
      assert has_element?(view, "#model-capability-notice", "fallback catalog")
      assert has_element?(view, "#permission-confirmation-panel")
      confirm_permission(view, "codex")
      refute has_element?(view, "#start-session-button[disabled]")
    end

    test "persists only submitted public selection ids and renders both on the session page", %{
      conn: conn
    } do
      stub_stop_llm("ok")
      model_id = hd(default_model_ids("native"))
      {:ok, view, _html} = live_observatory(conn)
      confirm_permission(view, "native", "operator-approval", model_id: model_id)

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Use this model",
                   "model_id" => model_id,
                   "permission_mode_id" => "operator-approval",
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      await_session(session_id)

      started =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started"))

      events = Events.list_session(session_id)
      assert {:ok, folded} = Selections.fold(events)
      assert folded == started.payload["selections"]

      assert started.payload["selections"]["requested"]["model_id"] == model_id

      assert started.payload["selections"]["effective"]["model"] == %{
               "id" => model_id,
               "source" => "session_override"
             }

      assert started.payload["selections"]["requested"]["permission_mode_id"] ==
               "operator-approval"

      assert started.payload["selections"]["effective"]["permission_mode"] == %{
               "id" => "operator-approval",
               "source" => "session_override"
             }

      refute Jason.encode!(started.payload) =~ "provider-value-for"
      refute Jason.encode!(started.payload) =~ "permission-value-for"

      {:ok, session_view, _html} = live(conn, to)
      assert has_element?(session_view, "#session-effective-model-id", model_id)
      assert has_element?(session_view, "#session-model-source", "Session override")
      assert has_element?(session_view, "#session-requested-model-id", model_id)
      assert has_element?(session_view, "#session-effective-permission-id", "operator-approval")
      assert has_element?(session_view, "#session-permission-source", "Session override")
      assert has_element?(session_view, "#session-requested-permission-id", "operator-approval")

      assert get_in(folded, ["effective", "model"]) == %{
               "id" => model_id,
               "source" => "session_override"
             }

      assert get_in(folded, ["effective", "permission_mode"]) == %{
               "id" => "operator-approval",
               "source" => "session_override"
             }
    end

    test "a system prompt typed into the form overrides the default", %{conn: conn} do
      stub_stop_llm("ok")

      {:ok, view, _html} = live_observatory(conn)
      assert has_element?(view, "#system-prompt-field textarea[name='new_session[system]']")
      confirm_permission(view, "native")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Say hi",
                   "system" => "You are terse.",
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      await_session(session_id)

      request = session_id |> Events.list_session() |> Enum.find(&(&1.type == "llm.request"))

      assert [%{"role" => "system", "content" => "You are terse."} | _] =
               request.payload["raw"]["messages"]
    end

    test "starts in the explicitly selected Project workspace", %{conn: conn} do
      folder = Path.join(System.tmp_dir!(), "stateagent-session-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Demo", folder_path: folder})
      stub_stop_llm("ok")

      {:ok, view, _html} = live_observatory(conn)
      assert has_element?(view, "#workspace-selector select[name='new_session[project_id]']")
      change_project(view, "native", project.id)
      confirm_permission(view, "native", "", project_id: project.id)

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Use the project",
                   "project_id" => Integer.to_string(project.id),
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      await_session(session_id)

      resolved =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "workspace.resolved"))

      assert resolved.type == "workspace.resolved"
      assert resolved.payload["kind"] == "project"
      assert resolved.payload["path"] == project.folder_path
      assert resolved.payload["project_id"] == project.id
    end

    test "persists an expanded project file reference exactly in session.started", %{conn: conn} do
      folder = Path.join(System.tmp_dir!(), "expanded-mention-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Expanded mention", folder_path: folder})
      stub_stop_llm("ok")

      {:ok, view, _html} = live_observatory(conn)
      change_project(view, "native", project.id)
      confirm_permission(view, "native", "", project_id: project.id)
      expanded = ~s|Review @file("lib/alpha file.ex") exactly|

      assert {:error, {:live_redirect, %{to: "/observatory/session/" <> session_id}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => expanded,
                   "project_id" => Integer.to_string(project.id),
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      await_session(session_id)

      assert Enum.any?(Events.list_session(session_id), fn
               %Event{type: "session.started", payload: %{"prompt" => ^expanded}} -> true
               _event -> false
             end)
    end

    test "a deleted selection navigates to its durable workspace failure", %{conn: conn} do
      folder = Path.join(System.tmp_dir!(), "stateagent-stale-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Stale", folder_path: folder})

      {:ok, view, _html} = live_observatory(conn)
      change_project(view, "native", project.id)
      confirm_permission(view, "native", "", project_id: project.id)
      {:ok, _deleted} = Projects.delete_project(project)

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Cannot start",
                   "project_id" => Integer.to_string(project.id),
                   "permission_mode_confirmation" => "true"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      assert [%{type: "workspace.failed", payload: payload}] = Events.list_session(session_id)
      assert payload["code"] == "project_not_found"
      refute Agent.alive?(session_id)
    end

    test "a blank prompt starts nothing", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)

      html =
        view
        |> form("#new-session-form", %{"new_session" => %{"prompt" => "   "}})
        |> render_submit()

      assert html =~ "Prompt cannot be empty"
      assert has_element?(view, "#no-sessions")
    end

    test "an unknown runner takes precedence over blank prompt validation", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)

      assert has_element?(view, "#new-session-form")

      html =
        render_submit(view, "start_session", %{
          "new_session" => %{"prompt" => "   ", "runner" => "unknown"}
        })

      assert html =~ "Unknown runner selection"
      refute html =~ "Prompt cannot be empty"
    end

    test "an unknown runner with a prompt shows a validation error", %{conn: conn} do
      {:ok, view, _html} = live_observatory(conn)

      html =
        render_submit(view, "start_session", %{
          "new_session" => %{"prompt" => "Say hi", "runner" => "unknown"}
        })

      assert html =~ "Unknown runner selection"
      assert has_element?(view, "#no-sessions")
    end

    test "a session with a registered process shows the live indicator", %{conn: conn} do
      test_pid = self()

      Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        send(test_pid, {:llm_request_started, self()})

        receive do
          :go ->
            Stateagent.LLMStubs.respond(conn, body, %{
              "choices" => [
                %{
                  "index" => 0,
                  "finish_reason" => "stop",
                  "message" => %{"role" => "assistant", "content" => "done"}
                }
              ]
            })
        end
      end)

      {:ok, view, _html} = live_observatory(conn)

      {:ok, session_id} = Agent.start_session("hold the line", native_acknowledged_opts())
      assert_receive {:llm_request_started, llm_pid}, 5_000

      assert has_element?(view, "#session-#{session_id}", "running")
      assert has_element?(view, "#live-#{session_id}")

      send(llm_pid, :go)
      await_session(session_id)
    end

    test "offers persona and orchestration-pattern pickers with the configured choices", %{
      conn: conn
    } do
      {:ok, persona} =
        Stateagent.Personas.create_persona(%{"name" => "Reviewer", "prompt" => "Review."})

      {:ok, view, _html} = live_observatory(conn)

      assert has_element?(view, "#persona-pattern-selector")
      assert has_element?(view, "#new-session-persona option[value='#{persona.id}']", "Reviewer")
      assert has_element?(view, "#new-session-persona option[value='']")

      pattern_html = view |> element("#new-session-orchestration-pattern") |> render()

      for pattern <- ["autonomous_delegator", "prompt_feeder", "serial_pipeline"] do
        assert pattern_html =~ "value=\"#{pattern}\""
      end
    end

    test "starts a session with a persona and pattern, recorded verbatim on the spine", %{
      conn: conn
    } do
      stub_stop_llm("hi")

      {:ok, persona} =
        Stateagent.Personas.create_persona(%{
          "name" => "Snapshot",
          "description" => "Recorded full text",
          "prompt" => "You are a snapshot persona.",
          "composition" => "layer",
          "tool_allowlist" => ["read_file"]
        })

      {:ok, view, _html} = live_observatory(conn)
      confirm_permission(view, "native")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{
                   "prompt" => "Say hi",
                   "permission_mode_confirmation" => "true",
                   "persona_id" => Integer.to_string(persona.id),
                   "orchestration_pattern" => "prompt_feeder"
                 }
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      await_session(session_id)

      started =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started"))

      assert started.payload["orchestration_pattern"] == "prompt_feeder"

      snapshot = started.payload["persona"]
      assert snapshot["id"] == persona.id
      assert snapshot["name"] == "Snapshot"
      assert snapshot["prompt"] == "You are a snapshot persona."
      assert snapshot["composition"] == "layer"
      assert snapshot["tool_allowlist"] == ["read_file"]
    end

    test "a session without explicit persona choices records the defaults", %{conn: conn} do
      stub_stop_llm("hi")

      {:ok, view, _html} = live_observatory(conn)
      confirm_permission(view, "native")

      assert {:error, {:live_redirect, %{to: to}}} =
               view
               |> form("#new-session-form", %{
                 "new_session" => %{"prompt" => "Plain", "permission_mode_confirmation" => "true"}
               })
               |> render_submit()

      assert "/observatory/session/" <> session_id = to
      await_session(session_id)

      started =
        session_id
        |> Events.list_session()
        |> Enum.find(&(&1.type == "session.started"))

      assert started.payload["orchestration_pattern"] == "autonomous_delegator"
      assert started.payload["persona"] == nil
    end

    test "previews and launches with the persona's permission mode", %{conn: conn} do
      {:ok, persona} =
        Stateagent.Personas.create_persona(%{
          "name" => "Editor",
          "prompt" => "Edit.",
          "permission_mode_id" => "accept-edits"
        })

      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "claude")
      render_async(view)
      assert has_element?(view, "#permission-chooser", "Plan only")

      view
      |> form("#new-session-form", %{"new_session" => %{"persona_id" => persona.id}})
      |> render_change(%{"_target" => ["new_session", "persona_id"]})

      assert has_element?(view, "#permission-chooser", "Persona default")
      assert has_element?(view, "#permission-chooser", "Accept edits")

      # The persona's broader mode still needs the operator's confirmation.
      assert has_element?(view, "#start-session-button[disabled]")
    end

    test "says why a persona with a tool allowlist cannot start on another runner", %{
      conn: conn
    } do
      {:ok, persona} =
        Stateagent.Personas.create_persona(%{
          "name" => "Limited",
          "prompt" => "Read only.",
          "tool_allowlist" => ["read_file"]
        })

      {:ok, view, _html} = live_observatory(conn)
      change_runner(view, "claude")
      render_async(view)

      html =
        view
        |> form("#new-session-form", %{
          "new_session" => %{"prompt" => "Say hi", "persona_id" => persona.id}
        })
        |> render_submit()

      assert html =~ "tool allowlist"
      assert html =~ "Native runner"
      assert Stateagent.Events.Sessions.list_summaries() == []
    end

    test "a confirmation never covers a workspace path the form did not show", %{conn: conn} do
      root = Path.join(System.tmp_dir!(), "ack-#{System.unique_integer([:positive])}")
      [old, new] = Enum.map(["old", "new"], &Path.join(root, &1))
      Enum.each([old, new], &File.mkdir_p!/1)
      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, project} = Projects.create_project(%{"name" => "Moving", "folder_path" => old})

      {:ok, view, _html} = live_observatory(conn)

      view
      |> form("#new-session-form", %{"new_session" => %{"project_id" => project.id}})
      |> render_change(%{"_target" => ["new_session", "project_id"]})

      # Another tab moves the project while this form still shows the old path.
      {:ok, _project} = Projects.update_project(project, %{"folder_path" => new})

      confirm = fn ->
        view
        |> form("#new-session-form", %{
          "new_session" => %{"permission_mode_confirmation" => "true"}
        })
        |> render_change(%{"_target" => ["new_session", "permission_mode_confirmation"]})
      end

      assert confirm.() =~ "workspace path changed"
      assert has_element?(view, "#start-session-button[disabled]")
      assert has_element?(view, "option[value='#{project.id}']", "/new")

      confirm.()
      refute has_element?(view, "#start-session-button[disabled]")
    end

    test "fails closed when the selected persona no longer exists", %{conn: conn} do
      stub_stop_llm("hi")

      {:ok, view, _html} = live_observatory(conn)
      confirm_permission(view, "native")

      html =
        render_submit(view, "start_session", %{
          "new_session" => %{
            "prompt" => "Say hi",
            "permission_mode_confirmation" => "true",
            "persona_id" => "999999"
          }
        })

      assert html =~ "persona no longer exists"
      assert Stateagent.Events.Sessions.list_summaries() == []
    end
  end

  # Sessions no longer stop after their first turn: wait for it to go
  # idle, then close it so it does not outlive the sandbox.
  defp stub_stop_llm(text) do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      Stateagent.LLMStubs.respond(conn, body, %{
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => %{"role" => "assistant", "content" => text}
          }
        ]
      })
    end)
  end

  defp await_session(session_id) do
    case Agent.whereis(session_id) do
      nil ->
        :ok

      pid ->
        await_idle(pid)
        ref = Process.monitor(pid)
        :ok = Agent.close(session_id)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end
  end

  defp await_idle(pid, attempts \\ 400) do
    if :sys.get_state(pid).task == nil do
      :ok
    else
      assert attempts > 0, "session never went idle"

      receive do
      after
        5 -> :ok
      end

      await_idle(pid, attempts - 1)
    end
  end

  defp live_observatory(conn) do
    {:ok, view, html} = live(conn, ~p"/observatory")
    render_async(view)
    {:ok, view, html}
  end

  defp change_runner(view, runner_id) do
    render_change(view, "session_setup_changed", %{
      "_target" => ["new_session", "runner"],
      "new_session" => %{
        "prompt" => "",
        "runner" => runner_id,
        "model_id" => "",
        "permission_mode_id" => "",
        "permission_mode_confirmation" => "false",
        "system" => "",
        "project_id" => "temporary"
      }
    })
  end

  defp confirm_permission(view, runner_id, permission_mode_id \\ "", opts \\ []) do
    render_change(view, "session_setup_changed", %{
      "_target" => ["new_session", "permission_mode_confirmation"],
      "new_session" => %{
        "prompt" => "",
        "runner" => runner_id,
        "model_id" => Keyword.get(opts, :model_id, ""),
        "permission_mode_id" => permission_mode_id,
        "permission_mode_confirmation" => "true",
        "system" => "",
        "project_id" => project_value(Keyword.get(opts, :project_id, "temporary"))
      }
    })
  end

  defp change_project(view, runner_id, project_id) do
    render_change(view, "session_setup_changed", %{
      "_target" => ["new_session", "project_id"],
      "new_session" => %{
        "prompt" => "",
        "runner" => runner_id,
        "model_id" => "",
        "permission_mode_id" => "",
        "permission_mode_confirmation" => "false",
        "system" => "",
        "project_id" => project_value(project_id)
      }
    })
  end

  defp project_value(project_id) when is_integer(project_id), do: Integer.to_string(project_id)
  defp project_value(project_id), do: project_id

  defp native_acknowledged_opts do
    session_id = Agent.generate_session_id()
    {:ok, workspace} = Workspaces.preview_new(session_id)
    {:ok, runner} = Catalog.fetch("native")
    {:ok, requested} = RequestedSelections.new(%{})

    {:ok, policy} =
      SelectionPolicy.resolve(runner, requested,
        capability_loader: ObservatoryCapabilityCatalog,
        directory: workspace.path,
        workspace: workspace
      )

    [
      session_id: session_id,
      capability_loader: ObservatoryCapabilityCatalog,
      permission_acknowledgement: SelectionPolicy.permission_acknowledgement(policy, workspace)
    ]
  end

  defp change_permission(view, runner_id, permission_mode_id, previous_confirmation) do
    render_change(view, "session_setup_changed", %{
      "_target" => ["new_session", "permission_mode_id"],
      "new_session" => %{
        "prompt" => "",
        "runner" => runner_id,
        "model_id" => "",
        "permission_mode_id" => permission_mode_id,
        "permission_mode_confirmation" => previous_confirmation,
        "system" => "",
        "project_id" => "temporary"
      }
    })
  end

  defp put_capability_results(results) do
    config = Application.fetch_env!(:stateagent, :observatory_capability_test)
    Application.put_env(:stateagent, :observatory_capability_test, %{config | results: results})
  end

  defp default_model_ids("native") do
    [
      Stateagent.LLM.ChatCompletions.default_model(),
      "accounts/test/models/native-fast"
    ]
  end

  defp restore_env(key, nil), do: Application.delete_env(:stateagent, key)
  defp restore_env(key, value), do: Application.put_env(:stateagent, key, value)
end
