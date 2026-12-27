defmodule Stateagent.Browser.ProtocolTest do
  use ExUnit.Case, async: true

  alias Stateagent.Browser.{
    Capabilities,
    Operations,
    Protocol,
    ProtocolHash,
    Sensitive,
    WireEvidence
  }

  @fixture_root Path.expand("../../../priv/browser_host_fixtures/v1", __DIR__)

  test "reviewed v1 fixtures validate" do
    for name <- ~w(hello welcome request_snapshot response_restricted) do
      assert {:ok, _} = name |> fixture!() |> Protocol.validate()
    end
  end

  test "vocabulary is closed" do
    assert Protocol.operations() ==
             ~w(browser_status browser_attach browser_detach browser_navigate browser_snapshot browser_screenshot)

    request = fixture!("request_snapshot")

    assert {:error, %{code: :unsupported_protocol}} =
             Protocol.validate(%{request | "protocol_version" => 2})

    assert {:error, %{code: :unsupported_kind}} =
             Protocol.validate(%{request | "kind" => "command"})

    assert {:error, %{code: :unsupported_operation}} =
             Protocol.validate(put_in(request, ["body", "operation"], "evaluate"))
  end

  test "rejects malformed fields, oversized messages, and excessive depth" do
    request = fixture!("request_snapshot")

    assert {:error, %{code: :malformed_message}} =
             Protocol.validate(%{request | "sequence" => "four"})

    assert {:error, %{code: :malformed_message}} =
             Protocol.validate(%{request | "message_id" => ""})

    assert {:error, %{code: :message_too_large}} =
             Protocol.validate(
               put_in(request, ["body", "params", "value"], String.duplicate("x", 270_000))
             )

    deep = Enum.reduce(1..18, %{}, fn index, acc -> %{Integer.to_string(index) => acc} end)

    assert {:error, %{code: :message_too_deep}} =
             Protocol.validate(put_in(request, ["body", "params"], deep))

    assert {:error, %{code: :malformed_message}} =
             Protocol.validate(
               put_in(request, ["body", "params", "pairing_secret"], "never-wire-this")
             )

    for key <- ~w(pairing_code pairingCode private_key privateKey credentialValue) do
      assert {:error, %{code: :malformed_message, message: message}} =
               Protocol.validate(put_in(request, ["body", "params", key], "SECRET-SENTINEL"))

      assert message == "authentication material is transport-only"
    end
  end

  test "canonical request hashes ignore transport fields and detect conflicts" do
    request = fixture!("request_snapshot")
    assert {:ok, hash} = Protocol.request_hash(request)

    retransmit = %{
      request
      | "message_id" => "different-message-id",
        "sequence" => 99,
        "sent_at" => "2026-08-30T14:00:00Z"
    }

    assert Protocol.request_hash(retransmit) == {:ok, hash}

    assert Protocol.canonical_hash(%{"b" => 2, "a" => %{"d" => 4, "c" => 3}}) ==
             Protocol.canonical_hash(%{"a" => %{"c" => 3, "d" => 4}, "b" => 2})

    assert Protocol.duplicate_outcome(nil, hash) == :new
    assert Protocol.duplicate_outcome(hash, elem(Protocol.request_hash(retransmit), 1)) == :replay

    assert Protocol.duplicate_outcome(
             hash,
             elem(
               Protocol.request_hash(
                 put_in(request, ["body", "params", "attachment_id"], "other-attachment")
               ),
               1
             )
           ) == {:error, "duplicate_conflict"}

    assert {:ok, {"generation-current", "request-current"}} =
             Protocol.duplicate_key("generation-current", "request-current")

    assert {:ok, first_scope} = Protocol.duplicate_key("generation-one", "same-request")
    assert {:ok, second_scope} = Protocol.duplicate_key("generation-two", "same-request")
    refute first_scope == second_scope
  end

  test "generation fencing and deadline checks return structured lifecycle errors" do
    assert :current = Protocol.generation_status("generation-current", "generation-current")

    assert {:error, "stale"} =
             Protocol.generation_status("generation-current", "generation-prior")

    assert :active = Protocol.deadline_status(101, 100)
    assert {:error, "timed_out"} = Protocol.deadline_status(100, 100)

    assert {:error, %{code: :malformed_message}} =
             Protocol.validate(%{
               fixture!("request_snapshot")
               | "sequence" => 9_007_199_254_740_992
             })

    assert :next = Protocol.sequence_status(0, nil, 1, "message-one")
    assert :next = Protocol.sequence_status(4, "message-four", 5, "message-five")
    assert :replay = Protocol.sequence_status(4, "message-four", 4, "message-four")

    assert {:error, "duplicate_conflict"} =
             Protocol.sequence_status(4, "message-four", 4, "other-message")

    assert {:error, "stale"} = Protocol.sequence_status(4, "message-four", 3, "message-three")

    assert {:error, "malformed_message"} =
             Protocol.sequence_status(4, "message-four", 6, "message-six")
  end

  test "capability snapshot is frozen and its hash is canonical" do
    hello = fixture!("hello")
    capabilities = get_in(hello, ["body", "capabilities"])
    announced = capabilities["capability_hash"]

    assert {:ok, ^announced} =
             capabilities |> Map.delete("capability_hash") |> Capabilities.hash()

    assert byte_size(announced) == 64

    changed = Map.put(capabilities, "native_input", true)
    assert {:error, %{code: :malformed_message}} = Capabilities.validate(changed)
  end

  test "wire evidence recursively redacts secrets and records bounded truncation" do
    sentinel = "SECRET-SENTINEL-MUST-NOT-LEAK"

    evidence =
      WireEvidence.sanitize(%{
        "authorization" => sentinel,
        "nested" => %{
          "pairing_secret" => sentinel,
          "session_token" => sentinel,
          "safe" => String.duplicate("a", 5_000)
        }
      })

    encoded = Jason.encode!(evidence.value)

    refute encoded =~ sentinel
    assert encoded =~ "[REDACTED]"
    assert evidence.metadata["redacted_fields"] == 3
    assert evidence.metadata["truncated_values"] == 1
    assert evidence.metadata["original_bytes"] > evidence.metadata["retained_bytes"]

    other =
      WireEvidence.sanitize(%{
        "authorization" => "A-DIFFERENT-SECRET",
        "nested" => %{
          "pairing_secret" => "A-DIFFERENT-SECRET",
          "session_token" => "A-DIFFERENT-SECRET",
          "safe" => String.duplicate("a", 5_000)
        }
      })

    assert evidence.metadata["sha256"] == other.metadata["sha256"]
  end

  test "structured failures reject unknown codes and redact details" do
    error =
      Protocol.structured_error("permission_revoked", "grant disappeared", %{"cookie" => "SECRET"})

    assert error["details"]["cookie"] == "[REDACTED]"
    assert error["message"] == "Browser permission was revoked"
    assert_raise ArgumentError, fn -> Protocol.structured_error("surprise", "unknown") end

    malicious =
      put_in(fixture!("response_restricted"), ["body", "error", "message"], "SECRET-SENTINEL")

    assert {:ok, normalized} = Protocol.validate(malicious)
    refute get_in(normalized, ["body", "error", "message"]) =~ "SENTINEL"
  end

  test "all six operations have reviewed request and result fixtures" do
    fixtures = fixture!("operations")
    assert Enum.map(fixtures, & &1["operation"]) == Protocol.operations()

    for %{"operation" => operation, "params" => params, "result" => result} <- fixtures do
      assert :ok = Operations.validate_request(operation, params)
      assert :ok = Operations.validate_result(operation, result)
      assert :ok = Operations.validate_exchange(operation, params, result)

      request_id =
        case params do
          %{"artifact_upload" => %{"request_id" => id}} -> id
          _ -> "request-operation-fixture"
        end

      request =
        fixture!("request_snapshot")
        |> put_in(["body", "request_id"], request_id)
        |> put_in(["body", "operation"], operation)
        |> put_in(["body", "params"], params)

      response =
        fixture!("response_restricted")
        |> put_in(["body"], %{
          "request_id" => request_id,
          "operation" => operation,
          "result" => result
        })

      assert {:ok, _} = Protocol.validate(request)
      assert {:ok, _} = Protocol.validate(response)
    end
  end

  test "operation schemas enforce target identity, navigation, snapshot, and artifact boundaries" do
    assert {:error, _} =
             Operations.validate_request("browser_attach", %{
               "user_gesture" => false,
               "attach_proposal_id" => "attach-proposal-current"
             })

    assert {:error, _} =
             Operations.validate_request("browser_attach", %{"user_gesture" => true})

    for stale_shaped <- ["", 42, String.duplicate("x", 129)] do
      assert {:error, _} =
               Operations.validate_request("browser_attach", %{
                 "user_gesture" => true,
                 "attach_proposal_id" => stale_shaped
               })
    end

    attach = fixture!("operations") |> Enum.at(1)

    assert {:error, _} =
             Operations.validate_result(
               "browser_attach",
               Map.delete(attach["result"], "attach_proposal_id")
             )

    assert {:error, _} =
             Operations.validate_result(
               "browser_attach",
               %{attach["result"] | "attach_proposal_id" => 42}
             )

    assert {:error, _} =
             Operations.validate_exchange(
               "browser_attach",
               attach["params"],
               %{attach["result"] | "attach_proposal_id" => "attach-proposal-stale"}
             )

    assert {:error, _} =
             Operations.validate_request("browser_navigate", %{
               "attachment_id" => "a",
               "document_id" => "d",
               "url" => "javascript:alert(1)"
             })

    assert {:error, _} =
             Operations.validate_request("browser_snapshot", %{"attachment_id" => "a"})

    screenshot = fixture!("operations") |> List.last() |> Map.fetch!("result")

    assert {:error, _} =
             Operations.validate_result(
               "browser_screenshot",
               Map.put(screenshot, "data", "base64-secret")
             )

    screenshot_fixture = fixture!("operations") |> List.last()
    upload = screenshot_fixture["params"]["artifact_upload"]
    receipt = screenshot_fixture["result"]["artifact_receipt"]

    assert :ok =
             Operations.validate_request(
               "browser_screenshot",
               screenshot_fixture["params"],
               upload["deadline_ms"]
             )

    assert :ok =
             Operations.validate_request(
               "browser_screenshot",
               screenshot_fixture["params"],
               upload["deadline_ms"],
               upload["request_id"]
             )

    assert {:error, _} =
             Operations.validate_request(
               "browser_screenshot",
               screenshot_fixture["params"],
               upload["deadline_ms"],
               "other-request"
             )

    assert {:error, _} =
             Operations.validate_request(
               "browser_screenshot",
               screenshot_fixture["params"],
               upload["deadline_ms"] + 1
             )

    assert {:error, _} =
             Operations.validate_request(
               "browser_screenshot",
               put_in(
                 screenshot_fixture["params"],
                 ["artifact_upload", "expires_at"],
                 "2026-08-30T13:31:01Z"
               ),
               upload["deadline_ms"]
             )

    assert {:error, _} =
             Operations.validate_exchange(
               "browser_screenshot",
               screenshot_fixture["params"],
               put_in(
                 screenshot_fixture["result"],
                 ["artifact_receipt", "upload_id"],
                 "other-upload"
               )
             )

    assert {:error, _} =
             Operations.validate_exchange(
               "browser_screenshot",
               screenshot_fixture["params"],
               put_in(
                 screenshot_fixture["result"],
                 ["artifact_receipt", "byte_size"],
                 upload["max_bytes"] + 1
               )
             )

    refute Map.has_key?(receipt, "data")
    refute Map.has_key?(receipt, "base64")

    snapshot = fixture!("operations") |> Enum.at(4) |> Map.fetch!("result")

    assert {:error, _} =
             Operations.validate_result(
               "browser_snapshot",
               put_in(snapshot, ["nodes", Access.at(0), "value"], "sensitive field value")
             )

    navigate = fixture!("operations") |> Enum.at(3)

    assert {:error, _} =
             Operations.validate_exchange(
               "browser_navigate",
               navigate["params"],
               %{navigate["result"] | "document_id" => navigate["params"]["document_id"]}
             )
  end

  test "sensitive classifier covers adversarial key variants without leaking evidence" do
    keys =
      ~w(authToken prefix_password passwordSuffix clientSecret session-cookie bearerAuthorization api-key CredentialValue refresh_token mytoken apikeySuffix pairing_code pairingCode private_key privateKey sshPrivateKey)

    assert Enum.all?(keys, &Sensitive.key?/1)
    refute Sensitive.key?("author_name")

    evidence =
      keys
      |> Map.new(&{&1, "SENTINEL"})
      |> Map.put("url", "https://user:SENTINEL@example.com/path?code=SENTINEL#SENTINEL")
      |> WireEvidence.sanitize()

    refute Jason.encode!(evidence.value) =~ "SENTINEL"
    assert evidence.metadata["redacted_fields"] == length(keys) + 1
  end

  test "protocol hash profile is deterministic, Unicode-safe, and rejects floats and unsafe integers" do
    for vector <- fixture!("hash_vectors") do
      canonical = vector["canonical"]
      sha256 = vector["sha256"]
      assert {:ok, ^canonical} = ProtocolHash.canonical_bytes(vector["value"])
      assert {:ok, ^sha256} = ProtocolHash.hash(vector["value"])
    end

    assert {:error, %{code: :unsupported_hash_value}} = ProtocolHash.hash(%{"float" => 1.5})

    assert {:error, %{code: :unsupported_hash_value}} =
             ProtocolHash.hash(%{"integer" => 9_007_199_254_740_992})

    assert {:error, %{code: :unsupported_hash_value}} =
             ProtocolHash.hash(%{<<255>> => "invalid key"})
  end

  defp fixture!(name) do
    @fixture_root
    |> Path.join(name <> ".json")
    |> File.read!()
    |> Jason.decode!()
  end
end
