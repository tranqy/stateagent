defmodule Stateagent.DiagnosticsTest do
  use ExUnit.Case, async: true

  alias Stateagent.Diagnostics

  @secret "SYNTHETIC_SECRET_NEVER_LOG"

  test "projects only bounded safe scalar fields without changing the input" do
    input = %{
      "type" => 503,
      code: :provider_failed,
      tag: String.duplicate("x", 140),
      correlation_id: "corr-17",
      message: @secret,
      reason: %{password: @secret},
      unknown: [:nested, @secret]
    }

    original = :erlang.term_to_binary(input)

    assert %{
             code: "provider_failed",
             type: "503",
             tag: tag,
             correlation_id: "corr-17"
           } = Diagnostics.safe_error(input)

    assert byte_size(tag) == 128
    assert :erlang.term_to_binary(input) == original
    refute inspect(Diagnostics.safe_error(input)) =~ @secret
  end

  test "drops nested allowlisted values and recognizes fixed typed tuple tags" do
    assert Diagnostics.safe_error(%{code: %{value: @secret}, tag: [@secret]}) == %{}
    assert Diagnostics.safe_error({:error, :timeout}) == %{tag: "timeout"}
    assert Diagnostics.safe_error({:exit, "worker_down"}) == %{tag: "worker_down"}
    assert Diagnostics.safe_error({:unknown, @secret}) == %{}
  end

  test "scrubs credentials and URL secrets from allowlisted strings" do
    cases = [
      "Authorization: Bearer #{@secret}",
      "Authorization=Basic #{@secret}",
      "api_key=#{@secret}",
      "token:#{@secret}",
      "password='#{@secret}'",
      "secret=\"#{@secret}\"",
      "Cookie: session=#{@secret}",
      "https://user:#{@secret}@example.test/path?token=#{@secret}#fragment",
      "malformed https:/user:#{@secret}@example.test/path?token=#{@secret}",
      "protocol relative //user:#{@secret}@example.test/path#token=#{@secret}",
      "failed at /relative/path?api_key=#{@secret}#trace",
      "relative-path?api_key=#{@secret}",
      "embedded ../path?token=#{@secret} and malformed https://host/path?x=#{@secret}"
    ]

    for unsafe <- cases do
      safe = Diagnostics.safe_error(%{code: unsafe}).code
      refute safe =~ @secret
      refute safe =~ "?"
      refute safe =~ "#fragment"
    end
  end

  test "is total for arbitrary and malformed terms" do
    terms = [
      nil,
      self(),
      make_ref(),
      fn -> @secret end,
      {:error, <<255, 254>>},
      %{code: <<255, 254>>, type: {:nested, @secret}},
      %RuntimeError{message: @secret},
      [@secret, %{token: @secret}]
    ]

    for term <- terms do
      assert is_map(Diagnostics.safe_error(term))
      assert is_binary(Diagnostics.format_error(term))
      refute Diagnostics.format_error(term) =~ @secret
    end
  end

  test "formats fields deterministically and falls back to a fixed message" do
    reason = %{tag: :timeout, correlation_id: "corr-2", type: "transport", code: 17}

    assert Diagnostics.format_error(reason) ==
             "operation failed (code=17, type=transport, tag=timeout, correlation_id=corr-2)"

    assert Diagnostics.format_error(%{message: @secret}) == "operation failed"

    assert Diagnostics.format_error(%{message: @secret}, "Could not resume session") ==
             "Could not resume session"
  end
end
