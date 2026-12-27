defmodule Stateagent.RedactionTest do
  use ExUnit.Case, async: true

  alias Stateagent.Redaction

  describe "redact/1 (replace policy)" do
    test "recursively redacts credentials, headers, cookies, passwords, and private values" do
      input = %{
        "token" => "opaque-token-value",
        "api_key" => "sk-live-123",
        "authorization" => "Bearer secret",
        "cookie" => "session=secret",
        "nested" => [
          %{"password" => "hunter2", "client_secret" => "shhh"},
          %{"headers" => %{"x-api-key" => "zap"}},
          %{"provider_value" => "opaque-provider-selector"}
        ]
      }

      sanitized = Redaction.redact(input)

      assert sanitized["token"] == "[REDACTED]"
      assert sanitized["api_key"] == "[REDACTED]"
      assert sanitized["authorization"] == "[REDACTED]"
      assert sanitized["cookie"] == "[REDACTED]"

      assert Enum.at(sanitized["nested"], 0) == %{
               "password" => "[REDACTED]",
               "client_secret" => "[REDACTED]"
             }

      assert Enum.at(sanitized["nested"], 1)["headers"] == "[REDACTED]"
      assert Enum.at(sanitized["nested"], 2)["provider_value"] == "[ADAPTER_PRIVATE]"
      refute inspect(sanitized) =~ "opaque"
    end

    test "matches the union of every secret-key spelling the module replaced" do
      input = %{
        "apiKey" => "a",
        "x-api-key" => "b",
        "anthropic-api-key" => "c",
        "refreshToken" => "d",
        "proxy_authorization" => "e",
        "privateKey" => "f",
        "passwd" => "g",
        "set-cookie" => "h",
        "credentials" => "i",
        "request_headers" => %{"any" => "thing"},
        "auth" => "j",
        "public" => "kept",
        "model_id" => "kept-id"
      }

      sanitized = Redaction.redact(input)

      for key <- [
            "apiKey",
            "x-api-key",
            "anthropic-api-key",
            "refreshToken",
            "proxy_authorization",
            "privateKey",
            "passwd",
            "set-cookie",
            "credentials",
            "request_headers",
            "auth"
          ] do
        assert sanitized[key] == "[REDACTED]", "expected #{key} to be redacted"
      end

      assert sanitized["public"] == "kept"
      assert sanitized["model_id"] == "kept-id"
    end

    test "walks maps, lists, tuples, and atom keys; leaves scalars and structs intact" do
      assert Redaction.redact(%{:api_key => "x", "usage" => {"a", "b"}}) == %{
               :api_key => "[REDACTED]",
               "usage" => ["a", "b"]
             }

      assert Redaction.redact([%{"secret_key" => 1}, 2]) == [%{"secret_key" => "[REDACTED]"}, 2]
      assert Redaction.redact("plain string") == "plain string"
      assert Redaction.redact(nil) == nil
      assert Redaction.redact(42) == 42

      struct = %Date{year: 2026, month: 9, day: 5, calendar: Calendar.ISO}
      assert Redaction.redact(struct) == struct
    end
  end

  describe "redact/2 with sensitive: :drop" do
    test "removes sensitive keys entirely and keeps every other entry verbatim" do
      input = %{
        "model" => "anthropic/claude-sonnet-4-5",
        "token" => "config-secret",
        "headers" => %{"authorization" => "Bearer secret"},
        "unrelated" => %{"theme" => "dark"},
        "providers" => [%{"id" => "anthropic", "apiKey" => "catalog-secret"}]
      }

      dropped = Redaction.redact(input, sensitive: :drop)

      assert dropped == %{
               "model" => "anthropic/claude-sonnet-4-5",
               "unrelated" => %{"theme" => "dark"},
               "providers" => [%{"id" => "anthropic"}]
             }

      refute inspect(dropped) =~ "secret"
    end

    test "does not mark adapter-private keys" do
      assert Redaction.redact(%{"provider_value" => "kept"}, sensitive: :drop) == %{
               "provider_value" => "kept"
             }
    end
  end

  describe "event_payload/2" do
    test "redacts untrusted tool.result and runner.raw payloads" do
      payload = %{"name" => "probe", "result" => %{"api_key" => "sk-live"}}

      assert Redaction.event_payload("tool.result", payload) == %{
               "name" => "probe",
               "result" => %{"api_key" => "[REDACTED]"}
             }

      assert Redaction.event_payload("runner.raw", %{
               "raw" => %{"headers" => %{"authorization" => "Bearer x"}}
             }) == %{"raw" => %{"headers" => "[REDACTED]"}}
    end

    test "passes other event types through untouched" do
      payload = %{"raw" => %{"api_key" => "sk-live"}}

      assert Redaction.event_payload("llm.response", payload) == payload
      assert Redaction.event_payload("llm.request", payload) == payload
    end
  end
end
