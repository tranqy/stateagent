defmodule Stateagent.RuntimeApiKeyTest do
  use ExUnit.Case, async: false

  alias Stateagent.LLM.ChatCompletions
  alias Stateagent.Runner.Native.Discovery

  @runtime_config Path.expand("../../config/runtime.exs", __DIR__)
  @synthetic_key "synthetic-runtime-key"

  setup do
    previous = Application.fetch_env!(:stateagent, :llm)

    on_exit(fn -> Application.put_env(:stateagent, :llm, previous) end)

    :ok
  end

  test "test runtime skips ambient provider configuration" do
    assert_runtime(:test, @synthetic_key, :absent, "test-skipped")
  end

  test "dev and other environments snapshot nonblank keys" do
    assert_runtime(:dev, @synthetic_key, :present, "configured")
    assert_runtime(:staging, @synthetic_key, :present, "configured")
  end

  test "dev and other environments warn once and boot with missing or blank keys" do
    for environment <- [:dev, :staging], key <- [nil, "  \t"] do
      {output, 0} = run_runtime(environment, key, :absent)

      assert count_message(output, warning()) == 1
      assert output =~ "RESULT=unconfigured"
    end
  end

  test "production requires a nonblank key at boot" do
    assert_runtime(:prod, @synthetic_key, :present, "configured")

    for key <- [nil, " \n"] do
      {output, status} = run_runtime(:prod, key, :absent)

      assert status != 0
      assert output =~ "FIREWORKS_API_KEY is missing or blank"
      refute output =~ @synthetic_key
    end
  end

  test "chat uses application config and explicit overrides without an ambient fallback" do
    Application.put_env(:stateagent, :llm,
      base_url: "https://network-must-not-run.invalid/v1",
      api_key: "configured-key",
      plug: {Req.Test, __MODULE__}
    )

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer explicit-key"]
      Req.Test.json(conn, %{"id" => "stubbed"})
    end)

    assert {:ok, %{"id" => "stubbed"}} =
             ChatCompletions.create_chat_completion(%{}, api_key: "explicit-key")
  end

  test "missing chat configuration returns a typed error without requesting" do
    Application.put_env(:stateagent, :llm,
      base_url: "https://network-must-not-run.invalid/v1",
      plug: {Req.Test, __MODULE__}
    )

    Req.Test.stub(__MODULE__, fn _conn ->
      flunk("missing credentials must not issue a request")
    end)

    assert {:error, :missing_api_key} = ChatCompletions.create_chat_completion(%{})
  end

  test "native discovery uses explicit then configured keys and does not request when missing" do
    Application.put_env(:stateagent, :llm,
      base_url: "https://network-must-not-run.invalid/v1",
      api_key: "configured-key",
      plug: {Req.Test, __MODULE__}
    )

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer explicit-key"]
      Req.Test.json(conn, %{"data" => [%{"id" => "synthetic/model"}]})
    end)

    assert {:ok, %{availability: :available}} =
             Discovery.capabilities(api_key: "explicit-key", observed_at: DateTime.utc_now())

    Application.put_env(:stateagent, :llm,
      base_url: "https://network-must-not-run.invalid/v1",
      plug: {Req.Test, __MODULE__}
    )

    Req.Test.stub(__MODULE__, fn _conn ->
      flunk("missing credentials must not issue a request")
    end)

    assert {:ok, capabilities} = Discovery.capabilities(observed_at: DateTime.utc_now())
    assert capabilities.reason == {:using_curated_fallback, :missing_api_key}
  end

  defp assert_runtime(environment, key, expectation, result) do
    {output, 0} = run_runtime(environment, key, expectation)

    assert output =~ "RESULT=#{result}"
    refute output =~ @synthetic_key
  end

  defp run_runtime(environment, key, expectation) do
    fixture_source = """
    import Config
    config :stateagent, :llm,
      base_url: "https://synthetic.invalid/v1",
      model: "synthetic/model",
      max_tokens: 123,
      plug: :synthetic_plug
    import_config #{inspect(@runtime_config)}
    """

    script = """
    fixture = Path.join(System.tmp_dir!(), "stateagent-runtime-#{System.unique_integer([:positive])}.exs")

    File.write!(fixture, #{inspect(fixture_source)})

    {config, _imports} =
      Config.Reader.read_imports!(fixture,
        env: String.to_atom(System.fetch_env!("SYNTHETIC_CONFIG_ENV"))
      )

    File.rm!(fixture)

    llm = config |> Keyword.get(:stateagent, []) |> Keyword.get(:llm, [])
    expected = System.get_env("EXPECTED_SYNTHETIC_KEY")

    unless Keyword.take(llm, [:base_url, :model, :max_tokens, :plug]) ==
             [
               base_url: "https://synthetic.invalid/v1",
               model: "synthetic/model",
               max_tokens: 123,
               plug: :synthetic_plug
             ] do
      raise "runtime config did not preserve provider settings"
    end

    case {System.fetch_env!("KEY_EXPECTATION"), Keyword.get(llm, :api_key)} do
      {"present", ^expected} -> IO.puts("RESULT=configured")
      {"absent", nil} -> IO.puts("RESULT=" <> System.fetch_env!("ABSENT_RESULT"))
      _ -> raise "runtime key policy assertion failed"
    end
    """

    env = [
      {"SYNTHETIC_CONFIG_ENV", Atom.to_string(environment)},
      {"FIREWORKS_API_KEY", key},
      {"EXPECTED_SYNTHETIC_KEY", key},
      {"KEY_EXPECTATION", Atom.to_string(expectation)},
      {"ABSENT_RESULT", if(environment == :test, do: "test-skipped", else: "unconfigured")},
      {"DATABASE_PATH", "/tmp/stateagent-runtime-config-test.db"},
      {"SECRET_KEY_BASE", String.duplicate("s", 64)}
    ]

    System.cmd("elixir", ["-e", script], env: env, stderr_to_stdout: true)
  end

  defp warning, do: "FIREWORKS_API_KEY is not configured; LLM sessions will fail"

  defp count_message(output, message) do
    output |> String.split(message) |> length() |> Kernel.-(1)
  end
end
