defmodule Stateagent.Browser.ProtocolTotalityTest do
  @moduledoc """
  `Protocol.validate/1` runs on unauthenticated join payloads, and on host
  messages inside the shared broker, so it must return a tagged result for every JSON value, never raise.
  """

  use ExUnit.Case, async: true

  alias Stateagent.Browser.{Protocol, WireEvidence}

  @mutations_per_seed 1_000
  @keys ~w(body data error operation code message details kind params result
           request_id deadline_ms artifact_upload capabilities host sequence url nodes)

  test "bodies whose optional fields have the wrong shape are rejected or accepted, never raised" do
    for {kind, body} <- [
          {"protocol_error", %{}},
          {"protocol_error", %{"error" => nil}},
          {"protocol_error", %{"error" => %{"code" => 1, "message" => "x"}}},
          {"host_event", %{"operation" => 5}},
          {"ping", %{"operation" => %{"nested" => true}}},
          {"ping", %{"error" => %{"code" => "not-a-code"}}},
          {"cancel", %{"request_id" => "request-1", "error" => %{"code" => []}}}
        ] do
      assert_total(envelope(kind, body))
    end

    assert {:error, %{code: :malformed_message}} =
             Protocol.validate(envelope("protocol_error", %{}))
  end

  test "a hello carrying unrelated error and operation fields does not raise" do
    hello = fixture("hello")

    assert_total(put_in(hello, ["body", "operation"], 5))
    assert_total(put_in(hello, ["body", "error"], %{"code" => "not-a-code"}))
  end

  test "generated mutations of every message kind always produce a tagged result" do
    # Fixed seed: a failure prints the envelope and reproduces on every run.
    :rand.seed(:exsss, {1, 2, 3})

    for seed <- valid_envelopes(), _ <- 1..@mutations_per_seed do
      seed |> mutate_envelope() |> assert_total()
    end
  end

  test "every generator seed is itself valid" do
    for seed <- valid_envelopes(), do: assert({:ok, _} = Protocol.validate(seed))
  end

  test "arbitrary JSON values always produce a tagged result" do
    :rand.seed(:exsss, {4, 5, 6})
    for _ <- 1..3_000, do: assert_total(json(4))
  end

  test "evidence truncated inside a multibyte character stays encodable" do
    value = %{"note" => "a" <> String.duplicate("é", 4_096)}
    assert {:ok, _json} = value |> WireEvidence.sanitize() |> Jason.encode()
  end

  defp assert_total(value) do
    result =
      try do
        Protocol.validate(value)
      rescue
        error -> flunk("raised #{inspect(error)} for #{inspect(value, limit: :infinity)}")
      end

    case result do
      {:ok, %{"kind" => _}} -> :ok
      {:error, %{code: code, message: message}} when is_atom(code) and is_binary(message) -> :ok
      other -> flunk("untagged result #{inspect(other)} for #{inspect(value, limit: :infinity)}")
    end
  end

  # Most mutations stay inside the body, past the envelope checks.
  defp mutate_envelope(envelope) do
    if :rand.uniform(4) == 1,
      do: mutate(envelope, :rand.uniform(3)),
      else: Map.update!(envelope, "body", &mutate(&1, :rand.uniform(3)))
  end

  defp mutate(value, 0), do: value
  defp mutate(value, times), do: value |> mutate_once() |> mutate(times - 1)

  defp mutate_once(map) when is_map(map) and map_size(map) > 0 do
    key = map |> Map.keys() |> Enum.random()

    case :rand.uniform(10) do
      1 -> Map.delete(map, key)
      2 -> Map.put(map, Enum.random(@keys), json(2))
      3 -> Map.put(map, key, json(2))
      _ -> Map.update!(map, key, &mutate_once/1)
    end
  end

  defp mutate_once([_ | _] = list),
    do: List.update_at(list, :rand.uniform(length(list)) - 1, &mutate_once/1)

  defp mutate_once(_scalar), do: json(1)

  defp json(0), do: scalar()

  defp json(depth) do
    case :rand.uniform(4) do
      1 -> for _ <- 1..:rand.uniform(3), do: json(depth - 1)
      2 -> for _ <- 1..:rand.uniform(3), into: %{}, do: {Enum.random(@keys), json(depth - 1)}
      _ -> scalar()
    end
  end

  defp scalar do
    Enum.random([
      nil,
      true,
      false,
      0,
      -1,
      1,
      1.5,
      9_007_199_254_740_992,
      "",
      " ",
      "x",
      "é\n",
      "hello",
      "browser_status",
      "timed_out",
      "http://",
      "http://%zz?%zz",
      "-0001-01-01T00:00:00Z",
      "2026-01-01T00:00:00Z",
      [],
      %{}
    ])
  end

  defp envelope(kind, body) do
    %{
      "protocol_version" => 1,
      "kind" => kind,
      "message_id" => "message-1",
      "connection_generation" => "generation-1",
      "sequence" => 1,
      "sent_at" => "2026-01-01T00:00:00Z",
      "body" => body
    }
  end

  defp valid_envelopes do
    error = %{"code" => "timed_out", "message" => "late", "details" => %{"a" => 1}}

    exchanges =
      Enum.flat_map(fixture("operations"), fn exchange ->
        operation = exchange["operation"]
        upload = exchange["params"]["artifact_upload"] || %{}
        ids = %{"request_id" => upload["request_id"] || "request-1", "operation" => operation}
        deadline = upload["deadline_ms"] || 1_788_096_660_000
        request = Map.merge(ids, %{"deadline_ms" => deadline, "params" => exchange["params"]})

        [
          envelope("request", request),
          envelope("response", Map.put(ids, "result", exchange["result"])),
          envelope("response", Map.put(ids, "error", error))
        ]
      end)

    exchanges ++
      [
        fixture("hello"),
        fixture("welcome"),
        envelope("cancel", %{"request_id" => "request-1"}),
        envelope("host_event", %{"data" => %{"event" => "tab_closed"}}),
        envelope("protocol_error", %{"error" => error}),
        envelope("ping", %{}),
        envelope("pong", %{"data" => %{}})
      ]
  end

  defp fixture(name) do
    "../../../priv/browser_host_fixtures/v1/#{name}.json"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
  end
end
