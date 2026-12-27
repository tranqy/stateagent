defmodule StateagentWeb.BrowserChannelTest do
  use Stateagent.DataCase, async: false
  import ExUnit.CaptureLog
  import Phoenix.ChannelTest

  alias Stateagent.Browser.{Broker, Protocol}

  @endpoint StateagentWeb.Endpoint

  test "pairing authentication joins and malformed envelopes are rejected" do
    {:ok, pairing} = Broker.issue_pairing()

    assert {:ok, reply, socket} = join(%{"pairing_code" => pairing.pairing_code})
    assert is_binary(reply["credential"])
    assert reply["welcome"]["kind"] == "welcome"
    assert {:ok, _welcome} = Protocol.validate(reply["welcome"])
    assert is_binary(reply["welcome"]["connection_generation"])
    assert reply["welcome"]["body"]["accepted_protocol_version"] == 1

    wire_sentinel = "CHANNEL-WIRE-CREDENTIAL-SENTINEL"
    ref = push(socket, "envelope", %{"credential" => wire_sentinel})
    assert_reply ref, :error, %{"code" => "malformed_message"}

    refute inspect(Stateagent.Events.list_session("browser-host:#{reply["host_id"]}")) =~
             wire_sentinel

    assert :ok =
             Broker.disconnect(reply["host_id"], reply["welcome"]["connection_generation"])

    _ = :sys.get_state(Broker)
  end

  test "invalid authentication cannot join" do
    sentinel = "CHANNEL-CREDENTIAL-SENTINEL"

    assert {:error, %{"reason" => "unauthorized"}} =
             rejection = join(%{"pairing_code" => sentinel})

    refute inspect(rejection) =~ sentinel
    refute inspect(Stateagent.Events.list_session("browser-host:rejected")) =~ sentinel
  end

  test "credentials in the socket URL do not authenticate a join" do
    {:ok, pairing} = Broker.issue_pairing()

    {:ok, socket} =
      connect(StateagentWeb.BrowserSocket, %{"pairing_code" => pairing.pairing_code})

    assert {:error, _reason} = subscribe_and_join(socket, "browser:host", fixture!("hello"))

    assert {:error, %{"reason" => "unauthorized"}} =
             subscribe_and_join(socket, "browser:host", %{
               "auth" => %{},
               "hello" => fixture!("hello")
             })
  end

  test "joining does not log the pairing code" do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log = capture_log(fn -> join(%{"pairing_code" => "JOIN-LOG-SENTINEL"}) end)
    refute log =~ "JOIN-LOG-SENTINEL"
  end

  test "connecting does not log credentials an older extension puts in the URL" do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        connect(StateagentWeb.BrowserSocket, %{"credential" => "SOCKET-LOG-SENTINEL"})
      end)

    refute log =~ "SOCKET-LOG-SENTINEL"
  end

  test "malformed unauthenticated joins leave the broker and existing hosts alone" do
    {:ok, pairing} = Broker.issue_pairing()
    {:ok, reply, _socket} = join(%{"pairing_code" => pairing.pairing_code})
    broker = Process.whereis(Broker)
    hello = fixture!("hello")

    protocol_error = %{
      hello
      | "kind" => "protocol_error",
        "body" => %{}
    }

    protocol_error =
      Map.merge(protocol_error, %{"connection_generation" => "generation-1", "sequence" => 1})

    for payload <- [
          %{},
          hello,
          protocol_error,
          %{"auth" => %{}, "hello" => protocol_error},
          %{"auth" => %{}, "hello" => nil},
          %{"auth" => [], "hello" => hello},
          %{"auth" => %{}, "hello" => %{"kind" => "hello"}},
          %{"auth" => %{"pairing_code" => 1}, "hello" => hello},
          %{"auth" => %{"host_id" => [], "credential" => %{}}, "hello" => hello},
          %{"auth" => %{}, "hello" => put_in(hello, ["body", "operation"], 5)},
          %{"auth" => %{}, "hello" => put_in(hello, ["body", "error"], %{"code" => "x"})}
        ] do
      {:ok, socket} = connect(StateagentWeb.BrowserSocket, %{})
      assert {:error, %{"reason" => _}} = subscribe_and_join(socket, "browser:host", payload)
    end

    assert Process.whereis(Broker) == broker
    assert {:ok, %{connected: true}} = Broker.status(reply["host_id"])
    :ok = Broker.disconnect(reply["host_id"], reply["welcome"]["connection_generation"])
  end

  test "a join that fails for a transient reason is not reported as unauthorized" do
    {:ok, pairing} = Broker.issue_pairing()
    Application.put_env(:stateagent, :browser_event_emitter, fn _, _, _, _ -> {:error, :down} end)
    on_exit(fn -> Application.delete_env(:stateagent, :browser_event_emitter) end)

    assert {:error, %{"reason" => "unavailable"}} =
             join(%{"pairing_code" => pairing.pairing_code})
  end

  defp join(auth) do
    {:ok, socket} = connect(StateagentWeb.BrowserSocket, %{})

    subscribe_and_join(socket, "browser:host", %{"auth" => auth, "hello" => fixture!("hello")})
  end

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
