defmodule Stateagent.Browser.CredentialPersistenceTest do
  @moduledoc """
  Broker credentials survive restarts. A paired extension retries its
  stored bearer credential forever after a server restart, so the server has
  to remember it. Only credential HASHES are
  stored — the bearer credential itself never reaches disk.
  """

  use Stateagent.DataCase, async: false

  alias Stateagent.Browser.{Artifacts, Broker, CredentialStore}
  alias Stateagent.Events

  setup do
    name = Module.concat(__MODULE__, "Broker#{System.unique_integer([:positive])}")
    broker = start_supervised!({Broker, name: name})
    %{broker: broker, name: name, hello: fixture!("hello")}
  end

  test "a paired host reconnects with its stored credential after a broker restart",
       %{broker: broker, name: name, hello: hello} do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, first} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    restart_broker(name)

    {:ok, second} =
      Broker.connect(
        name,
        %{"host_id" => first.host_id, "credential" => first.credential},
        self(),
        hello
      )

    assert second.host_id == first.host_id
    assert second.generation != first.generation
    assert {:ok, %{connected: true}} = Broker.status(name, first.host_id)

    assert Enum.any?(Events.list_session("browser-host:#{first.host_id}"), fn event ->
             event.type == "browser.host.connected"
           end)
  end

  test "an unknown credential is still rejected after a restart", %{
    broker: broker,
    name: name,
    hello: hello
  } do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, first} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    restart_broker(name)

    assert {:error, :unauthorized} =
             Broker.connect(
               name,
               %{"host_id" => first.host_id, "credential" => "not-the-credential"},
               self(),
               hello
             )
  end

  test "a revoked host stays revoked across a restart", %{
    broker: broker,
    name: name,
    hello: hello
  } do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, first} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    assert :ok = Broker.revoke(broker, first.host_id)
    restart_broker(name)

    assert {:error, :unauthorized} =
             Broker.connect(
               name,
               %{"host_id" => first.host_id, "credential" => first.credential},
               self(),
               hello
             )
  end

  test "a re-paired host keeps its own identity across a restart", %{
    broker: broker,
    name: name,
    hello: hello
  } do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, first} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    {:ok, second_pairing} = Broker.issue_pairing(broker)

    {:ok, second} =
      Broker.connect(broker, %{"pairing_code" => second_pairing.pairing_code}, self(), hello)

    assert second.host_id != first.host_id

    restart_broker(name)

    # Re-pairing mints a separate host identity; the first credential remains
    # valid until explicitly revoked (pre-existing broker semantics).
    assert {:ok, %{host_id: host_id}} =
             Broker.connect(
               name,
               %{"host_id" => first.host_id, "credential" => first.credential},
               self(),
               hello
             )

    assert host_id == first.host_id

    assert {:ok, _} =
             Broker.connect(
               name,
               %{"host_id" => second.host_id, "credential" => second.credential},
               self(),
               hello
             )
  end

  # Those credentials travelled in URLs, so logs may still hold them.
  test "a credential stored by an older version is refused, before and after a restart", %{
    name: name,
    hello: hello
  } do
    {:ok, _} = CredentialStore.put_host("host-old", :crypto.hash(:sha256, "old-credential"))
    old = %{"host_id" => "host-old", "credential" => "old-credential"}

    for _ <- 1..2 do
      restart_broker(name)
      assert {:ok, _} = Broker.status(name, "host-old")
      assert {:error, :unauthorized} = Broker.connect(name, old, self(), hello)

      assert {:error, %{"code" => "unavailable"}} =
               Broker.authorize_artifact(name, "old-credential", "upload-1", "grant-1")
    end
  end

  test "an older credential cannot read artifacts, a newly paired one can after a restart", %{
    broker: broker,
    name: name,
    hello: hello
  } do
    {:ok, pairing} = Broker.issue_pairing(broker)

    {:ok, paired} =
      Broker.connect(broker, %{"pairing_code" => pairing.pairing_code}, self(), hello)

    {:ok, _} = CredentialStore.put_host("host-old", :crypto.hash(:sha256, "old-credential"))
    store_artifact!("artifact-old", "host-old")
    store_artifact!("artifact-new", paired.host_id)
    restart_broker(name)

    assert {:error, %{"code" => "unavailable"}} =
             Broker.fetch_artifact(name, "old-credential", "artifact-old")

    assert {:ok, %{artifact_ref: "artifact-new"}} =
             Broker.fetch_artifact(name, paired.credential, "artifact-new")

    # Past the credential check: only the grant is unknown.
    assert {:error, %{"code" => "stale"}} =
             Broker.authorize_artifact(name, paired.credential, "upload-1", "grant-1")
  end

  defp store_artifact!(ref, host_id) do
    {:ok, _} =
      Artifacts.store(%{
        artifact_ref: ref,
        host_id: host_id,
        connection_generation: "generation-1",
        session_id: "session-1",
        request_id: "request-1",
        causation_id: "event-1",
        media_type: "image/png",
        byte_size: 3,
        sha256: Base.encode16(:crypto.hash(:sha256, "png"), case: :lower),
        width: 1,
        height: 1,
        bytes: "png"
      })
  end

  defp restart_broker(name) do
    stop_supervised!(Broker)
    start_supervised!({Broker, name: name})
  end

  defp fixture!(name) do
    path = Path.expand("../../../priv/browser_host_fixtures/v1/#{name}.json", __DIR__)
    path |> File.read!() |> Jason.decode!()
  end
end
