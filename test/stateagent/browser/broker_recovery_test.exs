defmodule Stateagent.Browser.BrokerRecoveryTest do
  @moduledoc """
  The broker and the extension each keep their own copy of the sequence, lease
  and credential state. These tests pin the cases where the copies could drift.
  """

  use Stateagent.DataCase, async: false

  import ExUnit.CaptureLog

  alias Stateagent.Browser.Broker
  alias Stateagent.Events
  alias Stateagent.Repo

  @session "session-recovery"

  setup do
    name = Module.concat(__MODULE__, "Broker#{System.unique_integer([:positive])}")
    broker = start_supervised!({Broker, name: name})
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, connection} =
      Broker.connect(
        broker,
        %{"pairing_code" => pairing.pairing_code},
        self(),
        fixture!("hello")
      )

    %{broker: broker, name: name, connection: connection}
  end

  describe "inbound sequence" do
    test "a response that arrives after its deadline does not break later requests", context do
      status = request(context, "browser_status", %{}, deadline_in: 30)
      assert_receive {:request_result, {:error, %{"code" => "timed_out"}}}

      assert {:error, %{"code" => "stale"}} = respond(context, 1, status, detached_status())
      assert_round_trip(context, 2)
    end

    test "a response the broker cannot validate does not break later requests", context do
      status = request(context, "browser_status", %{}, deadline_in: 5_000)

      assert {:error, %{"code" => "malformed_message"}} =
               respond(context, 1, status, %{"unexpected" => true})

      assert :ok = respond(context, 2, status, detached_status())
      assert_receive {:request_result, {:ok, _}}
    end

    test "a refused host event does not break later requests", context do
      attach(context)

      assert {:error, %{"code" => "stale"}} =
               host_event(context, 3, %{"event" => "tab_closed", "attachment_id" => "other"})

      assert_round_trip(context, 4)
    end

    test "a gap is still refused and moves nothing", context do
      status = request(context, "browser_status", %{}, deadline_in: 5_000)

      assert {:error, %{"code" => "malformed_message"}} =
               respond(context, 7, status, detached_status())

      assert :ok = respond(context, 1, status, detached_status())
    end

    test "an envelope from another generation moves nothing", context do
      stale = put_in(context.connection.generation, "generation-other")
      status = request(context, "browser_status", %{}, deadline_in: 5_000)

      assert {:error, %{"code" => "stale"}} = respond(stale, 1, status, detached_status())
      assert :ok = respond(context, 1, status, detached_status())
    end

    test "an envelope whose events could not be saved can be sent again", context do
      status = request(context, "browser_status", %{}, deadline_in: 5_000)

      with_failing_events(fn ->
        assert {:error, %{"code" => "unavailable"}} =
                 respond(context, 1, status, detached_status())
      end)

      assert :ok = respond(context, 1, status, detached_status())
      assert_receive {:request_result, {:ok, _}}
    end
  end

  test "a restarted broker tells an old connection that it is disconnected", context do
    stop_supervised!(Broker)
    start_supervised!({Broker, name: context.name})
    context = %{context | broker: context.name}

    assert {:error, %{"code" => "disconnected"}} =
             host_event(context, 1, %{"event" => "detached"})
  end

  describe "detach by the operator" do
    test "releases the lease so another tab can be attached", context do
      attach(context)
      assert :ok = host_event(context, 3, %{"event" => "detached"})

      assert {:ok, %{attached: false, attachment: nil}} = status(context)

      assert %{"state" => "detached", "attachment_id" => "attachment-1"} =
               @session
               |> Events.list_session()
               |> Enum.filter(&(&1.type == "browser.attachment.changed"))
               |> List.last()
               |> Map.fetch!(:payload)

      attach(context, 4)
      assert {:ok, %{attached: true}} = status(context)
    end

    test "fails work in flight with a structured error", context do
      attach(context)

      snapshot =
        request(context, "browser_snapshot", %{
          "attachment_id" => "attachment-1",
          "document_id" => "document-1"
        })

      assert :ok = host_event(context, 3, %{"event" => "detached"})
      assert_receive {:request_result, {:error, %{"code" => "not_attached"}}}

      # The extension may still answer the request it was working on.
      assert {:error, %{"code" => "stale"}} = respond_error(context, 4, snapshot, "stale")
      assert_round_trip(context, 5)
    end

    test "withdraws an outstanding proposal", context do
      assert :ok = propose(context, 1)
      assert :ok = host_event(context, 2, %{"event" => "detached"})

      assert {:error, %{"code" => "restricted"}} =
               Broker.request(
                 context.broker,
                 @session,
                 context.connection.host_id,
                 "browser_attach",
                 %{"user_gesture" => true, "attach_proposal_id" => "proposal-1"}
               )
    end

    test "can be repeated when nothing is attached", context do
      assert :ok = host_event(context, 1, %{"event" => "detached"})
      assert :ok = host_event(context, 2, %{"event" => "detached"})
      assert_round_trip(context, 3)
    end

    test "a not_attached answer releases a lease the extension no longer holds", context do
      attach(context)

      snapshot =
        request(context, "browser_snapshot", %{
          "attachment_id" => "attachment-1",
          "document_id" => "document-1"
        })

      assert :ok = respond_error(context, 3, snapshot, "not_attached")
      assert {:ok, %{attached: false}} = status(context)
    end
  end

  describe "revocation" do
    test "reports a failed save, fences at once, and can be retried", context do
      %{broker: broker, name: name, connection: connection} = context
      reconnect = Map.new(Map.take(connection, [:host_id, :credential]), &stringify/1)

      Repo.query!("""
      CREATE TRIGGER refuse_revocation BEFORE UPDATE ON browser_host_credentials
      BEGIN SELECT RAISE(ABORT, 'injected'); END
      """)

      assert {:error, %{"code" => "unavailable"}} = Broker.revoke(broker, connection.host_id)

      generation = connection.generation
      assert_receive {:browser_fenced, ^generation}

      assert {:error, :unauthorized} =
               Broker.connect(broker, reconnect, self(), fixture!("hello"))

      assert {:error, %{"code" => "unavailable"}} = Broker.revoke(broker, connection.host_id)

      Repo.query!("DROP TRIGGER refuse_revocation")
      assert :ok = Broker.revoke(broker, connection.host_id)

      stop_supervised!(Broker)
      start_supervised!({Broker, name: name})

      assert {:error, :unauthorized} = Broker.connect(name, reconnect, self(), fixture!("hello"))
    end

    test "is saved even when its event cannot be", context do
      %{broker: broker, name: name, connection: connection} = context
      reconnect = Map.new(Map.take(connection, [:host_id, :credential]), &stringify/1)

      with_failing_events(fn ->
        assert {:error, %{"code" => "unavailable"}} = Broker.revoke(broker, connection.host_id)
      end)

      stop_supervised!(Broker)
      start_supervised!({Broker, name: name})

      assert {:error, :unauthorized} = Broker.connect(name, reconnect, self(), fixture!("hello"))
    end

    test "is saved for a host the broker could not load at boot", context do
      %{name: name, connection: connection} = context
      reconnect = Map.new(Map.take(connection, [:host_id, :credential]), &stringify/1)
      stop_supervised!(Broker)

      Repo.query!("ALTER TABLE browser_host_credentials RENAME TO unreadable_credentials")
      capture_log(fn -> start_supervised!({Broker, name: name}) end)

      capture_log(fn ->
        assert {:error, %{"code" => "unavailable"}} = Broker.revoke(name, connection.host_id)
      end)

      Repo.query!("ALTER TABLE unreadable_credentials RENAME TO browser_host_credentials")
      assert :ok = Broker.revoke(name, connection.host_id)

      stop_supervised!(Broker)
      start_supervised!({Broker, name: name})

      assert {:error, :unauthorized} = Broker.connect(name, reconnect, self(), fixture!("hello"))
    end
  end

  # The call's message is what a crash report or an exit reason prints.
  test "calls to the broker never carry a plaintext credential or pairing code" do
    secret = "BROKER-CALL-SENTINEL"
    hello = fixture!("hello")

    for call <- [
          &Broker.connect(&1, %{"pairing_code" => secret}, self(), hello),
          &Broker.connect(&1, %{"host_id" => "host-1", "credential" => secret}, self(), hello),
          &Broker.connect(&1, %{"unknown" => secret}, self(), hello),
          &Broker.authorize_artifact(&1, secret, "upload-1", "grant-1"),
          &Broker.fetch_artifact(&1, secret, "artifact-1")
        ] do
      exit_reason = catch_exit(call.(:no_such_broker))
      refute inspect(exit_reason, limit: :infinity, printable_limit: :infinity) =~ secret
    end
  end

  test "a hello is validated before it reaches the broker" do
    hello = put_in(fixture!("hello"), ["body", "padding"], String.duplicate("x", 300_000))

    assert {:error, :unauthorized} =
             Broker.connect(:no_such_broker, %{"pairing_code" => "code"}, self(), hello)
  end

  test "refused joins record a bounded number of events, and the rest are counted", context do
    refuse_joins(context, 30)
    assert length(Events.list_session("browser-host:rejected")) == 10

    assert end_rejection_window(context) =~ "20 more refused browser connections"

    # The next window records again, and has nothing to add when none were dropped.
    refuse_joins(context, 2)
    assert length(Events.list_session("browser-host:rejected")) == 12
    refute end_rejection_window(context) =~ "refused browser connections"
  end

  test "a request that expires while events cannot be saved is not retried in a tight loop",
       context do
    parent = self()
    on_exit(fn -> Application.delete_env(:stateagent, :browser_event_emitter) end)
    request(context, "browser_status", %{}, deadline_in: 200)

    Application.put_env(:stateagent, :browser_event_emitter, fn _, type, _, _ ->
      send(parent, {:refused, type})
      {:error, :down}
    end)

    assert_receive {:refused, "browser.request.failed"}, 1_000
    refute_receive {:refused, _type}, 100
    Application.delete_env(:stateagent, :browser_event_emitter)

    # The caller waits one second past the deadline, so it still gets the answer.
    assert_receive {:request_result, {:error, %{"code" => "timed_out"}}}, 1_000
  end

  test "a connection that dies while events cannot be saved is closed once they can", context do
    %{broker: broker, connection: %{host_id: host_id, credential: credential}} = context
    parent = self()
    transport = start_supervised!({Task, fn -> forward(parent) end}, id: :transport)

    {:ok, connection} =
      Broker.connect(
        broker,
        %{"host_id" => host_id, "credential" => credential},
        transport,
        fixture!("hello")
      )

    context = %{context | connection: connection}
    attach(context)
    :ok = Events.subscribe_session("browser-host:#{host_id}")

    on_exit(fn -> Application.delete_env(:stateagent, :browser_event_emitter) end)

    Application.put_env(:stateagent, :browser_event_emitter, fn _, type, _, _ ->
      send(parent, {:refused, type})
      {:error, :down}
    end)

    stop_supervised!(:transport)
    assert_receive {:refused, "browser.host.disconnected"}
    Application.delete_env(:stateagent, :browser_event_emitter)

    assert_receive {:stateagent_event, %{type: "browser.host.disconnected"}}, 3_000
    assert {:ok, %{connected: false, attached: false}} = status(context)

    assert {:error, %{"code" => "disconnected"}} =
             Broker.request(broker, @session, host_id, "browser_status", %{})
  end

  describe "a database that raises" do
    setup do
      Repo.query!("""
      CREATE TRIGGER refuse_events BEFORE INSERT ON events
      BEGIN SELECT RAISE(ABORT, 'injected'); END
      """)

      :ok
    end

    test "does not crash the broker on a join", context do
      log =
        capture_log(fn ->
          assert {:error, :unauthorized} =
                   Broker.connect(
                     context.broker,
                     %{"pairing_code" => "wrong"},
                     self(),
                     fixture!("hello")
                   )
        end)

      assert log =~ "browser broker database error"
      assert {:ok, %{connected: true}} = status(context)
    end

    test "does not crash the broker when a batch cannot be saved", context do
      capture_log(fn ->
        assert {:error, %{"code" => "unavailable"}} =
                 Broker.disconnect(
                   context.broker,
                   context.connection.host_id,
                   context.connection.generation
                 )
      end)

      assert {:ok, %{connected: true}} = status(context)
    end
  end

  defp refuse_joins(context, count) do
    for _ <- 1..count do
      assert {:error, :unauthorized} =
               Broker.connect(
                 context.broker,
                 %{"pairing_code" => "wrong"},
                 self(),
                 fixture!("hello")
               )
    end
  end

  # Delivers the broker's own timer message early.
  defp end_rejection_window(context) do
    capture_log(fn ->
      send(context.broker, :rejection_window_ended)
      _ = :sys.get_state(context.broker)
    end)
  end

  defp forward(parent) do
    receive do
      message -> send(parent, message)
    end

    forward(parent)
  end

  defp stringify({key, value}), do: {Atom.to_string(key), value}

  defp status(context),
    do: Broker.status(context.broker, context.connection.host_id, @session)

  defp assert_round_trip(context, sequence) do
    status = request(context, "browser_status", %{})
    assert :ok = respond(context, sequence, status, detached_status())
    assert_receive {:request_result, {:ok, %{"connection_status" => "connected"}}}
  end

  defp detached_status, do: %{"connection_status" => "connected", "attached" => false}

  defp attach(context, sequence \\ 1) do
    assert :ok = propose(context, sequence)

    attach =
      request(context, "browser_attach", %{
        "user_gesture" => true,
        "attach_proposal_id" => "proposal-#{sequence}"
      })

    assert :ok =
             respond(context, sequence + 1, attach, %{
               "attachment_id" => "attachment-#{sequence}",
               "document_id" => "document-#{sequence}",
               "attach_proposal_id" => "proposal-#{sequence}",
               "url" => "https://example.com/",
               "title" => "Example"
             })

    assert_receive {:request_result, {:ok, _}}
  end

  defp propose(context, sequence) do
    host_event(context, sequence, %{
      "event" => "attach_proposed",
      "attach_proposal_id" => "proposal-#{sequence}",
      "url" => "https://example.com/",
      "title" => "Example"
    })
  end

  defp request(context, operation, params, opts \\ []) do
    parent = self()
    deadline = System.system_time(:millisecond) + Keyword.get(opts, :deadline_in, 5_000)

    start_supervised!(
      Task.child_spec(fn ->
        result =
          Broker.request(context.broker, @session, context.connection.host_id, operation, params,
            deadline_ms: deadline
          )

        send(parent, {:request_result, result})
      end)
      |> Map.put(:id, {:request, System.unique_integer([:positive])})
    )

    assert_receive {:browser_request, %{"body" => %{"operation" => ^operation}} = envelope}
    envelope
  end

  defp respond(context, sequence, request, result) do
    body = request["body"] |> Map.take(["request_id", "operation"]) |> Map.put("result", result)
    deliver(context, "response", sequence, body)
  end

  defp respond_error(context, sequence, request, code) do
    error = %{"code" => code, "message" => code}
    body = request["body"] |> Map.take(["request_id", "operation"]) |> Map.put("error", error)
    deliver(context, "response", sequence, body)
  end

  defp host_event(context, sequence, data),
    do: deliver(context, "host_event", sequence, %{"data" => data})

  defp deliver(context, kind, sequence, body) do
    Broker.receive_envelope(context.broker, context.connection.host_id, %{
      "protocol_version" => 1,
      "kind" => kind,
      "message_id" => "message-#{System.unique_integer([:positive])}",
      "sent_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "connection_generation" => context.connection.generation,
      "sequence" => sequence,
      "body" => body
    })
  end

  defp with_failing_events(function) do
    Application.put_env(:stateagent, :browser_event_emitter, fn _, _, _, _ -> {:error, :down} end)
    function.()
  after
    Application.delete_env(:stateagent, :browser_event_emitter)
  end

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
