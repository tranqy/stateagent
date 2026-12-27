defmodule StateagentWeb.OperatorTokenTest do
  use ExUnit.Case, async: false

  alias StateagentWeb.OperatorToken

  @moduletag :tmp_dir

  setup do
    previous_token = Application.get_env(:stateagent, :observatory_token)
    previous_repo = Application.get_env(:stateagent, Stateagent.Repo)

    on_exit(fn ->
      Application.put_env(:stateagent, :observatory_token, previous_token)
      Application.put_env(:stateagent, Stateagent.Repo, previous_repo)
    end)

    :ok
  end

  test "generates a url-safe token at 0600 and reuses it", %{tmp_dir: dir} do
    path = Path.join(dir, "app.observatory_token")

    token = OperatorToken.load_or_create(path)

    assert token =~ ~r/\A[A-Za-z0-9_-]{43,}\z/
    assert byte_size(Base.url_decode64!(token, padding: false)) >= 32
    assert File.read!(path) == token <> "\n"
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

    assert OperatorToken.load_or_create(path) == token
  end

  test "regenerates a token when the file is empty", %{tmp_dir: dir} do
    path = Path.join(dir, "app.observatory_token")
    File.write!(path, "")

    token = OperatorToken.load_or_create(path)

    assert token != ""
    assert OperatorToken.load_or_create(path) == token
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
  end

  test "the token file lives next to the Repo database", %{tmp_dir: dir} do
    repo = Application.get_env(:stateagent, Stateagent.Repo)

    Application.put_env(
      :stateagent,
      Stateagent.Repo,
      Keyword.put(repo, :database, Path.join(dir, "stateagent_x.db"))
    )

    assert OperatorToken.path() == Path.join(dir, "stateagent_x.observatory_token")
  end

  test "without a configured token, current/0 uses and persists the file token", %{
    tmp_dir: dir
  } do
    repo = Application.get_env(:stateagent, Stateagent.Repo)
    database = Path.join(dir, "persist.db")
    Application.put_env(:stateagent, Stateagent.Repo, Keyword.put(repo, :database, database))
    Application.delete_env(:stateagent, :observatory_token)

    token = OperatorToken.current()

    assert File.read!(Path.join(dir, "persist.observatory_token")) == token <> "\n"
    assert OperatorToken.current() == token
    assert OperatorToken.valid?(token)
    refute OperatorToken.valid?("nope")
  end

  test "a configured token (OBSERVATORY_TOKEN) wins over the file" do
    Application.put_env(:stateagent, :observatory_token, "configured")

    assert OperatorToken.current() == "configured"
    assert OperatorToken.valid?("configured")
    refute OperatorToken.valid?("")
    refute OperatorToken.valid?(nil)
  end

  test "the fingerprint is not the token and changes with it" do
    token = "a-distinctive-observatory-token"
    refute OperatorToken.fingerprint(token) =~ token
    assert OperatorToken.fingerprint(token) == OperatorToken.fingerprint(token)
    assert OperatorToken.fingerprint("a") != OperatorToken.fingerprint("b")
  end

  test "login_url carries the token for the local listener" do
    Application.put_env(:stateagent, :observatory_token, "configured")

    port = StateagentWeb.Endpoint.config(:http)[:port]

    assert OperatorToken.login_url() == "http://127.0.0.1:#{port}/observatory?token=configured"
  end
end
