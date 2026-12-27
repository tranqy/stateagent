defmodule StateagentWeb.Observatory.SessionLiveTest do
  use StateagentWeb.ConnCase, async: false

  setup :log_in_operator

  import Phoenix.LiveViewTest
  import Stateagent.EventsFixtures

  alias Stateagent.Agent
  alias Stateagent.Events
  alias Stateagent.Events.Event
  alias Stateagent.Projects
  alias Stateagent.Repo
  alias StateagentWeb.Observatory.SessionLive

  describe "delegated permission acknowledgement" do
    setup do
      session_id = unique_session_id()
      delegation_id = "ack-ui"

      {:ok, context} =
        Stateagent.Delegation.Events.requested(session_id, %{
          delegation_id: delegation_id,
          requested: %{objective: "Review the repository"}
        })

      %{session_id: session_id, id: delegation_id, request: request_acknowledgement(context)}
    end

    test "shows the exact request and records who rejected it", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{c.session_id}")
      card = "#delegation-acknowledgement-#{c.id}"

      for shown <- [
            "Review the repository",
            "unlisted",
            "/work/a",
            "Full access",
            "commands: allowed"
          ],
          do: assert(has_element?(view, card, shown))

      assert has_element?(view, "#cancel-delegation-#{c.id}")
      view |> element("#decline-delegation-#{c.id}") |> render_click()

      assert has_element?(view, "#delegation-status-#{c.id}", "cancelled")
      refute has_element?(view, card)

      decided =
        Enum.find(Events.list_session(c.session_id), &(&1.type == "delegation.user_decided"))

      assert decided.payload["decision"]["actor"] == "local"
      assert decided.payload["decision"]["outcome"] == "rejected"
    end

    test "cancelling records the signed-in operator", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{c.session_id}")
      view |> element("#cancel-delegation-#{c.id}") |> render_click()
      assert has_element?(view, "#delegation-status-#{c.id}", "cancelled")

      cancelled =
        Enum.find(Events.list_session(c.session_id), &(&1.type == "delegation.cancelled"))

      assert cancelled.provenance["initiated_by"] == %{"type" => "user", "id" => "local"}
    end

    test "an approval for a replaced request is refused", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{c.session_id}")
      old = Stateagent.Delegation.Events.fold(Events.list_session(c.session_id))
      old_event = old.delegations[c.id].acknowledgement.event_id
      request_acknowledgement(c.request)

      render_click(view, "acknowledge_delegation", %{
        "delegation_id" => c.id,
        "event_id" => old_event,
        "decision" => "approve"
      })

      assert has_element?(view, "#flash-error", "replaced by a newer one")
      assert has_element?(view, "#delegation-status-#{c.id}", "awaiting_acknowledgement")
    end

    test "approving hands the request to the lifecycle", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{c.session_id}")
      view |> element("#acknowledge-delegation-#{c.id}") |> render_click()

      # The harness is not installed, so the launch itself fails after approval.
      assert has_element?(view, "#delegation-status-#{c.id}", "failed")

      node =
        Stateagent.Delegation.Events.fold(Events.list_session(c.session_id)).delegations[c.id]

      assert node.acknowledgement.decision["outcome"] == "approved"
      assert node.acknowledgement.decision["actor"] == "local"
    end

    defp request_acknowledgement(context) do
      {:ok, context} =
        Stateagent.Delegation.Events.acknowledgement_required(context, %{
          selection: %{harness_id: "unlisted", model_id: nil, permission_mode_id: "full"},
          acknowledgement: %{
            "permission_mode_id" => "full",
            "workspace" => %{"kind" => "project", "path" => "/work/a", "project_id" => 7}
          },
          permission_mode: %{
            label: "Full access",
            filesystem: :unrestricted,
            commands: :allowed,
            network: :allowed
          }
        })

      context
    end
  end

  test "an ask-first candidate without a model can be approved", %{conn: conn} do
    session_id = unique_session_id()

    {:ok, context} =
      Stateagent.Delegation.Events.requested(session_id, %{
        delegation_id: "no-model",
        requested: %{objective: "Review"}
      })

    {:ok, context} =
      Stateagent.Delegation.Events.candidate_evaluated(context, %{
        harness_id: "unlisted",
        model_id: nil,
        eligible?: true,
        exclusion_reasons: []
      })

    {:ok, _context} =
      Stateagent.Delegation.Events.selected(context, %{
        outcome: :ask_first,
        selection: nil,
        candidates: [],
        rationale: %{code: :policy_ask_first}
      })

    {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
    view |> element("[id^=approve-delegation-no-model-]") |> render_click()

    # The harness is not installed, so the launch fails after the approval.
    node =
      Stateagent.Delegation.Events.fold(Events.list_session(session_id)).delegations["no-model"]

    assert node.decision["outcome"] == "approved"
    assert node.status == :failed
  end

  describe "transcript view" do
    test "renders a restored ask-first command surface and rejects without launching", %{
      conn: conn
    } do
      session_id = unique_session_id()
      delegation_id = "ask-first-ui"

      {:ok, context} =
        Stateagent.Delegation.Events.requested(session_id, %{
          delegation_id: delegation_id,
          requested: %{objective: "Review the repository"}
        })

      {:ok, context} =
        Stateagent.Delegation.Events.candidate_evaluated(context, %{
          harness_id: "codex",
          model_id: "a/b",
          eligible?: true,
          exclusion_reasons: []
        })

      {:ok, context} =
        Stateagent.Delegation.Events.candidate_evaluated(context, %{
          harness_id: "claude",
          model_id: "sonnet",
          permission_mode_id: "default",
          eligible?: true,
          exclusion_reasons: []
        })

      {:ok, context} =
        Stateagent.Delegation.Events.candidate_evaluated(context, %{
          harness_id: "codex",
          model_id: "a-b",
          eligible?: true,
          exclusion_reasons: []
        })

      {:ok, _context} =
        Stateagent.Delegation.Events.selected(context, %{
          outcome: :ask_first,
          selection: nil,
          candidates: [],
          rationale: %{code: :policy_ask_first}
        })

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#delegation-decision-actions-#{delegation_id}")

      slash_button =
        "#approve-delegation-#{delegation_id}-#{candidate_dom_id("codex", "a/b")}"

      dash_button =
        "#approve-delegation-#{delegation_id}-#{candidate_dom_id("codex", "a-b")}"

      assert slash_button != dash_button
      assert has_element?(view, slash_button)
      assert has_element?(view, dash_button)

      assert has_element?(
               view,
               "button[phx-value-harness_id=claude][phx-value-permission_mode_id=default]"
             )

      assert has_element?(view, "#reject-delegation-#{delegation_id}")

      view |> element("#reject-delegation-#{delegation_id}") |> render_click()
      assert has_element?(view, "#delegation-status-#{delegation_id}", "cancelled")
      refute has_element?(view, "#delegation-decision-actions-#{delegation_id}")

      {:ok, restored, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(restored, "#delegation-status-#{delegation_id}", "cancelled")
      refute has_element?(restored, "#delegation-decision-actions-#{delegation_id}")
    end

    test "restores a delegated run tree and excludes ineligible candidates", %{conn: conn} do
      session_id = unique_session_id()
      delegation_id = "delegation-tree-test"

      {:ok, context} =
        Stateagent.Delegation.Events.requested(session_id, %{
          delegation_id: delegation_id,
          requested: %{objective: "Summarize the repository"}
        })

      {:ok, context} =
        Stateagent.Delegation.Events.candidate_evaluated(context, %{
          harness_id: "native",
          model_id: nil,
          eligible?: false,
          exclusion_reasons: [:disallowed]
        })

      {:ok, context} =
        Stateagent.Delegation.Events.selected(context, %{
          outcome: :ask_first,
          selection: nil,
          candidates: [],
          rationale: %{code: :policy_ask_first}
        })

      {:ok, context} =
        Stateagent.Delegation.Events.launched(context, %{
          workspace_lineage: %{
            schema_version: 1,
            delegation_id: delegation_id,
            relationship: :isolated_child,
            parent: %{kind: :temporary, path: "/tmp/parent", session_id: session_id},
            child: %{kind: :temporary, path: "/tmp/child", session_id: "child"}
          }
        })

      {:ok, _} =
        Stateagent.Delegation.Events.completed(context, %{result: %{"final_text" => "Done"}})

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#delegation-tree")
      assert has_element?(view, "#delegation-node-#{delegation_id}")
      assert has_element?(view, "#delegation-status-#{delegation_id}", "completed")
      assert has_element?(view, "#delegation-candidates-#{delegation_id}", "native")
      assert has_element?(view, "#delegation-workspace-#{delegation_id}", "isolated child")
      refute has_element?(view, "#cancel-delegation-#{delegation_id}")
    end

    test "shows effective Project identity from workspace events after the Project is deleted", %{
      conn: conn
    } do
      folder = Path.join(System.tmp_dir!(), "stateagent-detail-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(folder)
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Recorded project", folder_path: folder})
      session_id = unique_session_id()

      {:ok, _} =
        Events.emit(session_id, "workspace.resolved", %{
          "schema_version" => 1,
          "kind" => "project",
          "path" => folder,
          "project_id" => project.id
        })

      {:ok, _} =
        Events.emit(session_id, "session.started", %{"prompt" => "hello", "resumed" => true})

      {:ok, _deleted} = Projects.delete_project(project)

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#workspace-summary")
      assert has_element?(view, "#workspace-kind", "project")
      assert has_element?(view, "#workspace-path", folder)
      assert has_element?(view, "#workspace-project", "Project ##{project.id} (deleted)")
      assert has_element?(view, "#workspace-restored", "restored from event log")
    end

    test "shows observable workspace failures from normalized events", %{conn: conn} do
      session_id = unique_session_id()

      {:ok, _} =
        Events.emit(session_id, "workspace.failed", %{
          "schema_version" => 1,
          "code" => "project_not_found",
          "message" => "selected project does not exist",
          "details" => %{"project_id" => 404}
        })

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#workspace-failure", "selected project does not exist")
      assert has_element?(view, "#workspace-failure", "project_not_found")
      refute has_element?(view, "#workspace-path")
    end

    test "renders turn divider, prompt, assistant text, tool call and result", %{conn: conn} do
      session_id = seed_completed_session()

      {:ok, view, html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#transcript")
      assert has_element?(view, "#turn-divider-1")
      assert html =~ "What time is it in Tokyo?"
      assert html =~ "I&#39;ll check the current time in Tokyo."
      assert html =~ "It&#39;s 10:14 PM in Tokyo right now."
      assert has_element?(view, "#transcript .badge", "bash")
      assert html =~ "Sun Aug 24 22:14:03 JST 2026"
      assert html =~ "stop_reason: closed"

      # Contextual learning hooks into the guide.
      assert has_element?(view, "header a[href='/observatory/guide#loop']")
      assert has_element?(view, "#transcript a[href='/observatory/guide#tools']")
    end

    test "highlights errors", %{conn: conn} do
      session_id = seed_error_session()

      {:ok, view, html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#session-tabs")
      assert html =~ "rate limit exceeded"
      assert has_element?(view, "#transcript .text-error")
    end

    test "renders a normalized Codex runner response", %{conn: conn} do
      session_id = unique_session_id()

      {:ok, _} = Events.emit(session_id, "session.started", %{"prompt" => "Where am I?"})

      {:ok, _} =
        Events.emit(session_id, "llm.response", %{
          "wire" => %{
            "type" => "item.completed",
            "item" => %{"type" => "agent_message", "text" => "/workspace/project"}
          }
        })

      {:ok, _view, html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert html =~ "/workspace/project"
    end

    test "renders tool details from legacy Codex wire-only events", %{conn: conn} do
      session_id = unique_session_id()

      {:ok, _} = Events.emit(session_id, "session.started", %{"prompt" => "Where am I?"})

      {:ok, _} =
        Events.emit(session_id, "tool.call", %{
          "wire" => %{
            "type" => "item.started",
            "item" => %{
              "id" => "cmd-legacy",
              "type" => "command_execution",
              "command" => "pwd"
            }
          }
        })

      {:ok, _} =
        Events.emit(session_id, "tool.result", %{
          "wire" => %{
            "type" => "item.completed",
            "item" => %{
              "id" => "cmd-legacy",
              "type" => "command_execution",
              "aggregated_output" => "/workspace/project",
              "exit_code" => 0
            }
          }
        })

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#transcript .badge", "command_execution")
      assert has_element?(view, "#transcript details pre", "pwd")
      assert has_element?(view, "#transcript details pre", "/workspace/project")
      refute has_element?(view, "#transcript details pre", "null")
    end
  end

  describe "persona and pattern display" do
    test "shows the resolved pattern and the full-text persona snapshot", %{conn: conn} do
      session_id = unique_session_id()

      {:ok, _} =
        Events.emit(session_id, "session.started", %{
          "prompt" => "Hi",
          "orchestration_pattern" => "prompt_feeder",
          "persona" => %{
            "schema_version" => 1,
            "id" => 7,
            "name" => "Careful reviewer",
            "description" => "Reads before writes",
            "prompt" => "You are a careful reviewer.",
            "composition" => "layer",
            "tool_allowlist" => ["read_file"],
            "permission_mode_id" => nil
          }
        })

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#session-persona")
      assert has_element?(view, "#session-orchestration-pattern", "Prompt feeder")
      assert has_element?(view, "#session-persona-name", "Careful reviewer")
      assert has_element?(view, "#session-persona-description", "Reads before writes")
      assert has_element?(view, "#session-persona-composition", "layer")
      assert has_element?(view, "#session-persona-prompt", "You are a careful reviewer.")
    end

    test "a session without a persona renders the no-persona state and the resolved default", %{
      conn: conn
    } do
      session_id = unique_session_id()

      {:ok, _} =
        Events.emit(session_id, "session.started", %{
          "prompt" => "Hi",
          "orchestration_pattern" => "autonomous_delegator",
          "persona" => nil
        })

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#session-persona")
      assert has_element?(view, "#session-persona-none")
      assert has_element?(view, "#session-orchestration-pattern", "Autonomous delegator")
      refute has_element?(view, "#session-persona-name")
    end
  end

  defp candidate_dom_id(harness_id, model_id) do
    public_id = Enum.join([harness_id, model_id], <<0>>)
    readable = String.replace("#{harness_id}-#{model_id}", ~r/[^a-zA-Z0-9_-]/, "-")
    digest = public_id |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
    String.slice(readable, 0, 40) <> "-" <> String.slice(digest, 0, 16)
  end

  describe "raw event feed" do
    test "attaches live-edge controls only to entry-bearing tabs", %{conn: conn} do
      session_id = seed_completed_session()
      max_id = session_id |> Events.list_session() |> List.last() |> Map.fetch!(:id)

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(
               view,
               "#transcript[phx-hook][data-live-edge-id='#{max_id}']"
             )

      assert has_element?(view, "#transcript > [data-live-edge-sentinel]")

      assert has_element?(
               view,
               "#transcript > button[data-live-edge-jump][hidden]",
               "Jump to latest"
             )

      view |> element("#tab-raw") |> render_click()
      assert has_element?(view, "#raw-feed[phx-hook][data-live-edge-id='#{max_id}']")
      assert has_element?(view, "#raw-feed[data-preserve-prepends='true']")
      assert has_element?(view, "#raw-feed > [data-live-edge-sentinel]")

      assert has_element?(
               view,
               "#raw-feed > button[data-live-edge-jump][hidden]",
               "Jump to latest"
             )

      view |> element("#raw-toggle-tokens") |> render_click()
      assert has_element?(view, "#raw-feed[phx-hook]")

      view |> element("#tab-stats") |> render_click()
      refute has_element?(view, "#stats[phx-hook]")
      refute has_element?(view, "#stats [data-live-edge-sentinel]")
      refute has_element?(view, "#stats [data-live-edge-jump]")
    end

    test "shows every event with a type badge and renders payload JSON lazily on expand", %{
      conn: conn
    } do
      session_id = seed_completed_session()
      events = Events.list_session(session_id)
      started = Enum.find(events, &(&1.type == "session.started"))
      turn_started = Enum.find(events, &(&1.type == "turn.started"))
      request = Enum.find(events, &(&1.type == "llm.request"))
      turn_completed = Enum.find(events, &(&1.type == "turn.completed"))
      ended = Enum.find(events, &(&1.type == "session.ended"))

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      html = view |> element("#tab-raw") |> render_click()

      assert has_element?(view, "#raw-feed")
      assert has_element?(view, "#raw-#{started.event_id} .badge", "session.started")
      assert has_element?(view, "#raw-#{turn_started.event_id} .badge", "turn.started")
      assert has_element?(view, "#raw-#{turn_completed.event_id} .badge", "turn.completed")
      assert has_element?(view, "#raw-#{ended.event_id} .badge", "session.ended")

      # Payloads render lazily: rows start with a placeholder, and the JSON
      # is encoded server-side only when the row is expanded.
      response = Enum.find(events, &(&1.type == "llm.response"))

      assert html =~ "payload renders on expand"

      refute has_element?(view, "#raw-#{response.event_id} pre", "prompt_tokens")

      view
      |> element("#raw-#{response.event_id} summary")
      |> render_click()

      assert has_element?(view, "#raw-#{response.event_id} pre", "prompt_tokens")

      # llm.request rows carry the system-prompt learning note.
      assert has_element?(
               view,
               "#raw-#{request.event_id} a[href='/observatory/guide#system-prompt']"
             )
    end

    test "bounds raw rows, hides tokens by default, and preserves semantic folds", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, started} = Events.emit(session_id, "session.started", %{"prompt" => "bounded"})

      for n <- 1..120 do
        {:ok, _} = Events.emit(session_id, "llm.token", %{"delta" => "#{n}"})
      end

      {:ok, ended} = Events.emit(session_id, "session.ended", %{"stop_reason" => "closed"})

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      view |> element("#tab-raw") |> render_click()

      assert has_element?(view, "#raw-filter-state", "Token events hidden")
      assert has_element?(view, "#raw-hidden-token-count", "120 hidden token events")
      assert has_element?(view, "#raw-#{started.event_id}")
      assert has_element?(view, "#raw-#{ended.event_id}")
      refute has_element?(view, "#raw-feed .badge", "llm.token")

      view |> element("#tab-stats") |> render_click()
      assert render(view) =~ "122 events"
      view |> element("#tab-transcript") |> render_click()
      assert has_element?(view, "#session-prompt", "bounded")

      view |> element("#tab-raw") |> render_click()
      view |> element("#raw-toggle-tokens") |> render_click()
      assert has_element?(view, "#raw-filter-state", "Token events visible")
      assert has_element?(view, "#raw-hidden-token-count", "0 hidden of 120 token events")
      assert has_element?(view, "#raw-feed .badge", "llm.token")
      assert raw_row_count(view) == 50
    end

    test "loads exclusive earlier pages and keeps newer live structural rows", %{conn: conn} do
      session_id = unique_session_id()

      persisted =
        for n <- 1..225 do
          {:ok, event} = Events.emit(session_id, "error", %{"n" => n})
          event
        end

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      view |> element("#tab-raw") |> render_click()
      assert raw_row_count(view) == 50
      latest_id = List.last(persisted).id
      assert has_element?(view, "#raw-feed[data-live-edge-id='#{latest_id}']")

      view |> element("#raw-load-earlier") |> render_click()
      render_async(view, 1_000)
      assert raw_row_count(view) == 100
      assert has_element?(view, "#raw-feed[data-live-edge-id='#{latest_id}']")

      first_loaded = Enum.at(persisted, 125)
      assert has_element?(view, "#raw-#{first_loaded.event_id}")

      for expected_count <- [150, 200] do
        view |> element("#raw-load-earlier") |> render_click()
        render_async(view, 1_000)
        assert raw_row_count(view) == expected_count
      end

      refute has_element?(view, "#raw-load-earlier")

      {:ok, live_event} = Events.emit(session_id, "session.ended", %{"stop_reason" => "closed"})
      assert has_element?(view, "#raw-#{first_loaded.event_id}")
      assert has_element?(view, "#raw-#{live_event.event_id}")
      assert has_element?(view, "#raw-feed[data-live-edge-id='#{live_event.id}']")
      assert raw_row_count(view) == 200
    end

    test "deterministically ignores an async page from an obsolete filter generation" do
      stale_request = %{ref: make_ref(), cursor: 50, generation: 0, include_tokens?: false}

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          raw_pending: nil,
          raw_generation: 1,
          raw_next_cursor: nil,
          raw_include_tokens?: true,
          raw_window: []
        }
      }

      page = %{events: [%Event{id: 1}], has_more?: false, next_cursor: 1}

      assert {:noreply, returned} =
               SessionLive.handle_async({:raw_page, stale_request}, {:ok, page}, socket)

      assert returned.assigns.raw_window == []
      assert returned.assigns.raw_generation == 1
      assert returned.assigns.raw_pending == nil
    end
  end

  describe "stats view" do
    test "sums tokens, counts turns, and breaks usage down per turn", %{conn: conn} do
      session_id = seed_completed_session()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      view |> element("#tab-stats") |> render_click()

      assert has_element?(view, "#stat-input-tokens", "930")
      assert has_element?(view, "#stat-output-tokens", "82")
      assert has_element?(view, "#stat-turns", "1")
      assert has_element?(view, "#tool-lat-0", "bash")
      assert has_element?(view, "#tool-lat-0", "ms")

      # Per-turn breakdown: one turn, two rounds.
      assert has_element?(view, "#turn-stat-1", "930")
      assert has_element?(view, "#turn-stat-1", "82")
      assert has_element?(view, "#turn-stat-1", "2")
    end
  end

  describe "live updates" do
    test "new events for the session stream into the transcript", %{conn: conn} do
      session_id = seed_running_session()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      {:ok, _} =
        Events.emit(session_id, "tool.call", %{
          "id" => "toolu_live",
          "name" => "list_dir",
          "input" => %{"path" => "."}
        })

      assert has_element?(view, "#transcript .badge", "list_dir")
    end

    test "dedupes overlap by persisted id and accepts a higher id at the same timestamp", %{
      conn: conn
    } do
      session_id = seed_running_session()
      newest = session_id |> Events.list_session() |> List.last()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stale = %Event{
        id: newest.id,
        session_id: session_id,
        type: "session.ended",
        payload: %{"stop_reason" => "closed"},
        at: newest.at
      }

      send(view.pid, {:stateagent_event, stale})

      refute has_element?(view, "header .badge", "ended")
      assert has_element?(view, "header .badge", "running")

      newer =
        Repo.insert!(
          Event.changeset(%Event{}, %{
            session_id: session_id,
            type: "session.ended",
            payload: %{"stop_reason" => "closed"},
            at: newest.at,
            event_id: Ecto.UUID.generate()
          })
        )

      send(view.pid, {:stateagent_event, newer})

      assert has_element?(view, "header .badge", "ended")
    end

    test "token buffering retains the highest persisted id", %{conn: conn} do
      session_id = seed_running_session()
      newest = session_id |> Events.list_session() |> List.last()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      token = %Event{
        id: newest.id + 2,
        session_id: session_id,
        type: "llm.token",
        payload: %{"delta" => "x"},
        at: newest.at
      }

      send(view.pid, {:stateagent_event, token})
      assert render(view) =~ "#{length(Events.list_session(session_id)) + 1} events"

      stale_end = %{
        token
        | id: newest.id + 1,
          type: "session.ended",
          payload: %{"stop_reason" => "closed"}
      }

      send(view.pid, {:stateagent_event, stale_end})
      refute has_element?(view, "header .badge", "ended")

      send(view.pid, {:stateagent_event, %{stale_end | id: newest.id + 3}})
      assert has_element?(view, "header .badge", "ended")
    end

    test "an unknown session id renders empty and still accepts live events", %{conn: conn} do
      session_id = unique_session_id()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#no-events")

      {:ok, _} = Events.emit(session_id, "session.started", %{"prompt" => "hello there"})

      refute has_element?(view, "#no-events")
      assert render(view) =~ "hello there"
    end
  end

  describe "conversation controls" do
    setup do
      # Sessions run their loop in a task outside the test's $callers
      # chain, so the Req stub must be shared.
      Req.Test.set_req_test_to_shared()
      on_exit(fn -> Req.Test.set_req_test_to_private() end)
      :ok
    end

    test "idle project sessions autocomplete and persist exact file-reference text", %{conn: conn} do
      folder = Path.join(System.tmp_dir!(), "message-mention-project-#{Ecto.UUID.generate()}")
      File.mkdir_p!(Path.join(folder, "lib"))
      File.write!(Path.join(folder, "lib/alpha file.ex"), "not read by autocomplete")
      on_exit(fn -> File.rm_rf!(folder) end)
      {:ok, project} = Projects.create_project(%{name: "Message mentions", folder_path: folder})

      stub_multi_turn()
      session_id = unique_session_id()

      {:ok, ^session_id} =
        start_native_session("Start", session_id: session_id, project: project)

      await_idle(session_id)
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      authority = "#{session_id}:#{project.id}"

      assert has_element?(view, "#message-file-composer[phx-hook]")
      assert has_element?(view, "#message-text")

      render_hook(view, "file_mention_query", %{
        "composer" => "message",
        "authority" => authority,
        "query" => "alpha",
        "generation" => 1
      })

      assert has_element?(view, "#message-file-mentions")
      assert has_element?(view, "#message-file-chooser", "Browse all project files")
      render_async(view)

      assert has_element?(
               view,
               "#message-file-results [data-file-mention-path='lib/alpha file.ex']"
             )

      expanded = ~s|Review @file("lib/alpha file.ex") exactly|

      view
      |> form("#send-message-form", %{"message" => %{"text" => expanded}})
      |> render_submit()

      assert Enum.any?(Events.list_session(session_id), fn
               %Event{type: "message.user", payload: %{"text" => ^expanded}} -> true
               _event -> false
             end)

      await_idle(session_id)
      assert has_element?(view, "#transcript", expanded)
      close_and_down(session_id)
    end

    test "idle + alive: message form and Close; a sent message runs the next turn", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stub_multi_turn()
      :ok = Events.subscribe_session(session_id)
      {:ok, ^session_id} = start_native_session("What is 2+2?", session_id: session_id)

      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)

      # Idle and alive: the conversation continues here.
      assert has_element?(view, "#send-message-form")
      assert has_element?(view, "#close-session")
      refute has_element?(view, "#cancel-session")
      refute has_element?(view, "#resume-session")
      assert has_element?(view, "#send-message-form a[href='/observatory/guide#session']")

      view
      |> form("#send-message-form", %{"message" => %{"text" => "Now as one word."}})
      |> render_submit()

      assert_receive {:stateagent_event, %Event{type: "message.user"}}, 5_000

      assert_receive {:stateagent_event, %Event{type: "turn.completed", payload: completed}},
                     5_000

      assert completed["turn"] == 2
      await_idle(session_id)

      html = render(view)
      assert html =~ "Now as one word."
      assert html =~ "Four."
      assert has_element?(view, "#turn-divider-1")
      assert has_element?(view, "#turn-divider-2")

      # Close ends the session from the idle state.
      pid = Agent.whereis(session_id)
      ref = Process.monitor(pid)
      view |> element("#close-session") |> render_click()
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      assert render(view) =~ "stop_reason: closed"
      assert has_element?(view, "header .badge", "ended")
      refute has_element?(view, "#send-message-form")
    end

    test "while a turn runs: no message form, Cancel offered", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      test_pid = self()

      Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/inference/v1/models"} ->
            stub_native_models(conn)

          {"POST", "/inference/v1/chat/completions"} ->
            send(test_pid, {:llm_request_started, self()})

            receive do
              :never -> Req.Test.json(conn, %{})
            end
        end
      end)

      {:ok, ^session_id} = start_native_session("hang forever", session_id: session_id)
      assert_receive {:llm_request_started, _llm_pid}, 5_000

      assert has_element?(view, "#session-live")
      assert has_element?(view, "#cancel-session")
      assert has_element?(view, "#turn-running-note")
      refute has_element?(view, "#send-message-form")
      refute has_element?(view, "#close-session")

      # Neither a mid-turn context integration nor a failed tool call ends the
      # turn, so Cancel stays.
      mid_turn = %{"turn" => 1, "trigger" => "threshold"}

      for {type, payload} <- [
            {"context.integration.started", mid_turn},
            {"context.integration.completed", mid_turn},
            {"context.integration.failed", mid_turn},
            {"error", %{"stage" => "tool.call", "reason" => "unknown_tool"}}
          ] do
        {:ok, _event} = Events.emit(session_id, type, payload)
        _ = :sys.get_state(view.pid)

        assert has_element?(view, "#cancel-session")
        refute has_element?(view, "#close-session")
      end

      pid = Agent.whereis(session_id)
      ref = Process.monitor(pid)
      view |> element("#cancel-session") |> render_click()
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

      refute has_element?(view, "#cancel-session")
      assert render(view) =~ "stop_reason: cancelled"
      assert has_element?(view, "header .badge", "ended")
    end

    test "a round-budget pause offers 10- and 25-round extensions", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stub_round_extension_flow()
      :ok = Events.subscribe_session(session_id)

      {:ok, ^session_id} =
        start_native_session("Inspect deeply", session_id: session_id, max_turns: 2)

      assert_receive {:stateagent_event, %Event{type: "turn.paused"}}, 5_000
      await_idle(session_id)

      assert has_element?(view, "header .badge", "paused")
      assert has_element?(view, "#round-extension", "progress is retained after 2 rounds")
      assert has_element?(view, "#extend-turn-10", "Extend by 10 rounds")
      assert has_element?(view, "#extend-turn-25", "Extend by 25 rounds")
      refute has_element?(view, "#send-message-form")

      view |> element("#extend-turn-10") |> render_click()

      assert_receive {:stateagent_event,
                      %Event{type: "turn.extended", payload: %{"additional_rounds" => 10}}},
                     5_000

      assert_receive {:stateagent_event,
                      %Event{type: "turn.completed", payload: %{"final_text" => final_text}}},
                     5_000

      assert final_text == "Finished after extension."
      await_idle(session_id)

      assert has_element?(view, "header .badge", "idle")
      refute has_element?(view, "#round-extension")
      assert has_element?(view, "#send-message-form")
      assert render(view) =~ "Finished after extension."

      close_and_down(session_id)
    end

    test "a log-idle session with no live process renders stale with a Resume affordance",
         %{conn: conn} do
      session_id = seed_idle_session()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "header .badge", "stale")
      assert has_element?(view, "#stale-session-note")
      assert has_element?(view, "#resume-session")
      refute has_element?(view, "#send-message-form")
      refute has_element?(view, "#close-session")

      # Resume restarts the process under the same id; the page becomes a
      # live, idle conversation again.
      Req.Test.stub(Stateagent.LLM.ChatCompletions, &stub_native_models/1)
      :ok = Events.subscribe_session(session_id)
      view |> element("#resume-session") |> render_click()

      assert_receive {:stateagent_event,
                      %Event{type: "session.started", payload: %{"resumed" => true}}},
                     5_000

      assert has_element?(view, "#session-live")
      assert has_element?(view, "#send-message-form")
      refute has_element?(view, "#resume-session")

      # Clean up the resumed process.
      pid = Agent.whereis(session_id)
      ref = Process.monitor(pid)
      :ok = Agent.close(session_id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    end
  end

  describe "closing and resuming" do
    setup do
      Req.Test.set_req_test_to_shared()
      on_exit(fn -> Req.Test.set_req_test_to_private() end)
      :ok
    end

    # Stands in for a session process that is still registered for a moment
    # after it recorded `session.ended`.
    defp start_lingering_session(session_id, on_message) do
      test_pid = self()

      pid =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} = Registry.register(Stateagent.AgentRegistry, session_id, nil)
             send(test_pid, :registered)
             on_message.()
           end}
        )

      assert_receive :registered
      pid
    end

    defp emit_ended(session_id) do
      {:ok, _event} = Events.emit(session_id, "session.ended", %{"reason" => "closed"})
    end

    test "Close offers Resume even if the process outlives its last event", %{conn: conn} do
      session_id = seed_idle_session()

      start_lingering_session(session_id, fn ->
        receive do
          {:"$gen_call", from, :close} ->
            emit_ended(session_id)
            GenServer.reply(from, :ok)
            # Exit only after the page had time to handle the event.
            receive do: (:never -> :ok), after: (100 -> :ok)
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      view |> element("#close-session") |> render_click()

      assert has_element?(view, "header .badge", "ended")
      refute has_element?(view, "#session-live")
      assert has_element?(view, "#resume-session")
    end

    test "a session that ends by itself offers Resume once its process is gone", %{conn: conn} do
      session_id = seed_idle_session()
      pid = start_lingering_session(session_id, fn -> receive do: (:exit -> :ok) end)

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      emit_ended(session_id)
      assert has_element?(view, "header .badge", "ended")
      assert has_element?(view, "#session-live")

      :erlang.trace(view.pid, true, [:receive])
      send(pid, :exit)
      assert_receive {:trace, _view, :receive, {:DOWN, _ref, :process, ^pid, _reason}}, 1_000

      refute has_element?(view, "#session-live")
      assert has_element?(view, "#resume-session")
    end

    # The registry drops a dead process only when it handles the exit itself,
    # which can be after everyone else has seen it.
    defp suspend_registry do
      [{_id, partition, _type, _modules}] = Supervisor.which_children(Stateagent.AgentRegistry)
      :ok = :sys.suspend(partition)
      on_exit(fn -> :sys.resume(partition) end)
      partition
    end

    test "a closed session resumes while the registry still lists its old process", %{conn: conn} do
      stub_multi_turn()
      session_id = unique_session_id()
      {:ok, ^session_id} = start_native_session("What is 2+2?", session_id: session_id)
      await_idle(session_id)
      old_pid = Agent.whereis(session_id)

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      partition = suspend_registry()
      view |> element("#close-session") |> render_click()

      assert [{^old_pid, _value}] = Registry.lookup(Stateagent.AgentRegistry, session_id)
      refute Process.alive?(old_pid)
      refute Agent.alive?(session_id)
      refute has_element?(view, "#session-live")

      view |> element("#resume-session") |> render_click()
      new_pid = Agent.whereis(session_id)
      assert is_pid(new_pid) and new_pid != old_pid
      assert has_element?(view, "#session-live")
      assert has_element?(view, "#close-session")

      # The late cleanup of the old process leaves the new one registered.
      :ok = :sys.resume(partition)
      _ = :sys.get_state(partition)
      assert Agent.whereis(session_id) == new_pid
      close_and_down(session_id)
    end

    test "a closed session resumes and takes the next message", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stub_multi_turn()
      :ok = Events.subscribe_session(session_id)
      {:ok, ^session_id} = start_native_session("What is 2+2?", session_id: session_id)
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)

      ref = session_id |> Agent.whereis() |> Process.monitor()
      view |> element("#close-session") |> render_click()
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
      assert has_element?(view, "header .badge", "ended")

      view |> element("#resume-session") |> render_click()

      assert_receive {:stateagent_event,
                      %Event{type: "session.started", payload: %{"resumed" => true}}},
                     5_000

      assert has_element?(view, "header .badge", "idle")
      refute has_element?(view, "#resume-session")
      assert has_element?(view, "#close-session")

      # A fresh page load derives the same state from the stored log.
      {:ok, reloaded, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(reloaded, "header .badge", "idle")

      view
      |> form("#send-message-form", %{"message" => %{"text" => "Now as one word."}})
      |> render_submit()

      assert_receive {:stateagent_event,
                      %Event{type: "turn.completed", payload: %{"final_text" => "Four."}}},
                     5_000

      await_idle(session_id)
      assert render(view) =~ "Four."
      close_and_down(session_id)
    end
  end

  describe "permission approval cards" do
    setup do
      Req.Test.set_req_test_to_shared()
      on_exit(fn -> Req.Test.set_req_test_to_private() end)
      :ok
    end

    test "Allow executes the tool and leaves a decision line", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stub_bash_flow("echo approved")
      :ok = Events.subscribe_session(session_id)
      {:ok, ^session_id} = start_native_session("run a command", session_id: session_id)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: check_id,
                        payload: %{"status" => "pending"}
                      }},
                     5_000

      assert has_element?(view, "#permission-#{check_id}")
      assert has_element?(view, "#allow-#{check_id}")
      assert has_element?(view, "#deny-#{check_id}")

      assert has_element?(
               view,
               "#permission-#{check_id} a[href='/observatory/guide#permission-gate']"
             )

      view |> element("#allow-#{check_id}") |> render_click()
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)

      html = render(view)
      refute has_element?(view, "#allow-#{check_id}")
      assert has_element?(view, "#permission-#{check_id}", "allowed")
      assert html =~ "approved"
      assert html =~ "All done."

      close_and_down(session_id)
      assert render(view) =~ "stop_reason: closed"
    end

    test "Deny leaves an is_error result and a denied line", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stub_bash_flow("echo should-not-run")
      :ok = Events.subscribe_session(session_id)
      {:ok, ^session_id} = start_native_session("run a command", session_id: session_id)

      assert_receive {:stateagent_event,
                      %Event{
                        type: "permission.check",
                        event_id: check_id,
                        payload: %{"status" => "pending"}
                      }},
                     5_000

      view |> element("#deny-#{check_id}") |> render_click()
      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)

      html = render(view)
      assert has_element?(view, "#permission-#{check_id}", "denied")
      assert html =~ "permission denied by operator"

      close_and_down(session_id)
      assert render(view) =~ "stop_reason: closed"
    end

    test "an expired check is shown as a timeout, not as the operator's denial", %{conn: conn} do
      session_id = unique_session_id()
      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      stub_bash_flow("echo never")
      :ok = Events.subscribe_session(session_id)

      {:ok, ^session_id} =
        start_native_session("run a command", session_id: session_id, permission_timeout: 50)

      assert_receive {:stateagent_event, %Event{type: "turn.completed"}}, 5_000
      await_idle(session_id)
      check_id = pending_check_id(session_id)

      assert has_element?(view, "#approval-status-#{check_id}", "Timed out")
      assert has_element?(view, "#approval-authorizer-#{check_id}", "Nobody decided in time")
      refute has_element?(view, "#approval-authorizer-#{check_id}", "Operator")

      # A click from a page that still shows the card is refused.
      assert render_click(view, "decide", %{"id" => check_id, "decision" => "allow"}) =~
               "no longer waiting for a decision"

      close_and_down(session_id)
    end

    test "a pending check for a dead session renders without decision buttons", %{conn: conn} do
      session_id = seed_running_session()

      {:ok, _} =
        Events.emit(session_id, "tool.call", %{
          "id" => "call_dead",
          "name" => "bash",
          "input" => %{"command" => "echo hi"}
        })

      {:ok, check} =
        Events.emit(session_id, "permission.check", %{
          "tool_use_id" => "call_dead",
          "name" => "bash",
          "input" => %{"command" => "echo hi"},
          "status" => "pending"
        })

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#permission-#{check.event_id}")
      refute has_element?(view, "#allow-#{check.event_id}")
      assert render(view) =~ "no longer alive"
    end
  end

  describe "actor and execution provenance" do
    test "separates the active runner from the harness and renders a truthful allowed timeline",
         %{conn: conn} do
      session_id = seed_provenance_approval(:allowed, "codex")
      check_id = pending_check_id(session_id)
      first_event = session_id |> Events.list_session() |> List.first()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#active-runner", "Codex Agent")
      assert has_element?(view, "#enclosing-harness", "State Agent Harness")
      assert has_element?(view, "#approval-requester-#{check_id}", "Codex Agent requested")
      assert has_element?(view, "#approval-harness-#{check_id}", "State Agent Harness")
      assert has_element?(view, "#approval-authorizer-#{check_id}", "Operator allowed")
      assert has_element?(view, "#approval-executor-#{check_id}", "executed it")
      assert has_element?(view, "#approval-resumed-#{check_id}", "resumed reasoning")

      view |> element("#tab-raw") |> render_click()
      assert has_element?(view, "#raw-provenance-#{first_event.event_id}")
      assert has_element?(view, "#actor-raw-#{first_event.event_id}", "State Agent Harness")
    end

    test "denial names the operator without claiming execution or resumed reasoning", %{
      conn: conn
    } do
      session_id = seed_provenance_approval(:denied, "native")
      check_id = pending_check_id(session_id)

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#active-runner", "Native Agent")
      assert has_element?(view, "#approval-authorizer-#{check_id}", "Operator denied")
      refute has_element?(view, "#approval-executor-#{check_id}")
      refute has_element?(view, "#approval-resumed-#{check_id}")
    end

    test "reused tool ids in a later correlation cannot enrich an earlier denial", %{conn: conn} do
      session_id = seed_provenance_approval(:denied, "native")
      check_id = pending_check_id(session_id)
      later_correlation = Ecto.UUID.generate()
      runner = Events.actor(:runner, "native")

      {:ok, later_result} =
        Events.emit(
          session_id,
          "tool.result",
          %{"tool_use_id" => "call_prov", "name" => "bash", "content" => "later"},
          causation_id: Ecto.UUID.generate(),
          correlation_id: later_correlation,
          provenance:
            Events.provenance(:tool, "bash",
              executor: Events.actor(:os, "shell"),
              runner: runner
            )
        )

      {:ok, _} =
        Events.emit(session_id, "llm.request", %{"turn" => 2},
          causation_id: later_result.event_id,
          correlation_id: later_correlation,
          provenance: Events.provenance(:runner, "native", runner: runner)
        )

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")

      assert has_element?(view, "#approval-authorizer-#{check_id}", "Operator denied")
      refute has_element?(view, "#approval-executor-#{check_id}")
      refute has_element?(view, "#approval-resumed-#{check_id}")
    end

    test "legacy sessions and raw events explicitly identify unavailable provenance", %{
      conn: conn
    } do
      session_id = seed_completed_session()
      first_event = session_id |> Events.list_session() |> List.first()

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#active-runner", "Unknown actor (legacy)")

      view |> element("#tab-raw") |> render_click()

      assert has_element?(
               view,
               "#raw-legacy-#{first_event.event_id}",
               "Legacy event · provenance unavailable"
             )

      assert has_element?(view, "#actor-raw-#{first_event.event_id}", "Unknown actor (legacy)")
    end

    test "errors name the actor that recorded them", %{conn: conn} do
      session_id = unique_session_id()

      {:ok, _} =
        Events.emit(session_id, "error", %{"reason" => "runner failed"},
          provenance:
            Events.provenance(:runner, "opencode", runner: Events.actor(:runner, "opencode"))
        )

      {:ok, view, _html} = live(conn, ~p"/observatory/session/#{session_id}")
      assert has_element?(view, "#transcript [id^='actor-t-']", "OpenCode Agent")
      assert has_element?(view, "#opencode-server-notice")

      assert has_element?(
               view,
               "#opencode-server-notice a[href='/observatory#opencode-server']",
               "Manage server"
             )
    end
  end

  defp seed_provenance_approval(decision, runner_id) do
    session_id = unique_session_id()
    runner = Events.actor(:runner, runner_id)
    agent = Events.actor(:agent, runner_id)
    user = Events.actor(:user, "user")
    correlation_id = Ecto.UUID.generate()

    {:ok, _} =
      Events.emit(session_id, "session.started", %{"prompt" => "run it"},
        correlation_id: correlation_id,
        provenance: Events.provenance(:harness, "session", initiated_by: user, runner: runner)
      )

    {:ok, _} =
      Events.emit(
        session_id,
        "tool.call",
        %{"id" => "call_prov", "name" => "bash", "input" => %{"command" => "echo hi"}},
        correlation_id: correlation_id,
        provenance: Events.provenance(:agent, runner_id, initiated_by: user, runner: runner)
      )

    {:ok, _} =
      Events.emit(
        session_id,
        "permission.check",
        %{
          "tool_use_id" => "call_prov",
          "name" => "bash",
          "input" => %{"command" => "echo hi"},
          "status" => "pending"
        },
        correlation_id: correlation_id,
        provenance:
          Events.provenance(:harness, "permission_gate",
            initiated_by: agent,
            executor: Events.actor(:tool, "bash"),
            runner: runner
          )
      )

    {:ok, decision_event} =
      Events.emit(
        session_id,
        "permission.check",
        %{"tool_use_id" => "call_prov", "status" => Atom.to_string(decision)},
        correlation_id: correlation_id,
        provenance: Events.provenance(:operator, "operator", initiated_by: agent, runner: runner)
      )

    if decision == :allowed do
      {:ok, result_event} =
        Events.emit(
          session_id,
          "tool.result",
          %{
            "tool_use_id" => "call_prov",
            "name" => "bash",
            "content" => "hi",
            "is_error" => false
          },
          causation_id: decision_event.event_id,
          correlation_id: correlation_id,
          provenance:
            Events.provenance(:tool, "bash",
              initiated_by: agent,
              executor: Events.actor(:os, "shell"),
              runner: runner
            )
        )

      {:ok, _} =
        Events.emit(session_id, "llm.request", %{"turn" => 1},
          causation_id: result_event.event_id,
          correlation_id: correlation_id,
          provenance: Events.provenance(:runner, runner_id, initiated_by: user, runner: runner)
        )
    end

    session_id
  end

  defp stub_multi_turn do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/inference/v1/models"} ->
          stub_native_models(conn)

        {"POST", "/inference/v1/chat/completions"} ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(raw)

          text =
            case Enum.count(body["messages"], &(&1["role"] == "user")) do
              1 -> "2+2 equals 4."
              2 -> "Four."
            end

          Stateagent.LLMStubs.respond(conn, body, %{
            "choices" => [
              %{
                "index" => 0,
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => text}
              }
            ]
          })
      end
    end)
  end

  defp stub_bash_flow(command) do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/inference/v1/models"} ->
          stub_native_models(conn)

        {"POST", "/inference/v1/chat/completions"} ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(raw)

          response =
            case Enum.count(body["messages"], &(&1["role"] != "system")) do
              1 ->
                %{
                  "choices" => [
                    %{
                      "index" => 0,
                      "finish_reason" => "tool_calls",
                      "message" => %{
                        "role" => "assistant",
                        "content" => "",
                        "tool_calls" => [
                          %{
                            "id" => "call_1",
                            "type" => "function",
                            "function" => %{
                              "name" => "bash",
                              "arguments" => Jason.encode!(%{"command" => command})
                            }
                          }
                        ]
                      }
                    }
                  ]
                }

              3 ->
                %{
                  "choices" => [
                    %{
                      "index" => 0,
                      "finish_reason" => "stop",
                      "message" => %{"role" => "assistant", "content" => "All done."}
                    }
                  ]
                }
            end

          Stateagent.LLMStubs.respond(conn, body, response)
      end
    end)
  end

  defp stub_round_extension_flow do
    Req.Test.stub(Stateagent.LLM.ChatCompletions, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/inference/v1/models"} ->
          stub_native_models(conn)

        {"POST", "/inference/v1/chat/completions"} ->
          {:ok, raw, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(raw)
          message_count = Enum.count(body["messages"], &(&1["role"] != "system"))

          response =
            if message_count < 5 do
              %{
                "choices" => [
                  %{
                    "index" => 0,
                    "finish_reason" => "tool_calls",
                    "message" => %{
                      "role" => "assistant",
                      "content" => "",
                      "tool_calls" => [
                        %{
                          "id" => "call_#{message_count}",
                          "type" => "function",
                          "function" => %{
                            "name" => "list_dir",
                            "arguments" => Jason.encode!(%{"path" => "."})
                          }
                        }
                      ]
                    }
                  }
                ]
              }
            else
              %{
                "choices" => [
                  %{
                    "index" => 0,
                    "finish_reason" => "stop",
                    "message" => %{
                      "role" => "assistant",
                      "content" => "Finished after extension."
                    }
                  }
                ]
              }
            end

          Stateagent.LLMStubs.respond(conn, body, response)
      end
    end)
  end

  defp start_native_session(prompt, opts) do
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

  defp stub_native_models(conn) do
    assert conn.method == "GET"
    assert conn.request_path == "/inference/v1/models"

    Req.Test.json(conn, %{
      "data" => [%{"id" => Stateagent.LLM.ChatCompletions.default_model()}]
    })
  end

  defp pending_check_id(session_id) do
    session_id
    |> Events.list_session()
    |> Enum.find(&(&1.type == "permission.check" and &1.payload["status"] == "pending"))
    |> Map.fetch!(:event_id)
  end

  defp await_idle(session_id), do: assert(:ok = Agent.await_idle(session_id, 5_000))

  defp close_and_down(session_id) do
    pid = Agent.whereis(session_id)
    ref = Process.monitor(pid)
    assert :ok = Agent.close(session_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp raw_row_count(view) do
    view
    |> render()
    |> then(&Regex.scan(~r/id="raw-[0-9a-f-]{36}"/, &1))
    |> length()
  end
end
