# render_async/2 also uses this limit; the 100ms default is too short on a busy machine.
ExUnit.start(assert_receive_timeout: 1_000)
Ecto.Adapters.SQL.Sandbox.mode(Stateagent.Repo, :manual)

repository_root =
  Path.join(System.tmp_dir!(), "stateagent-test-repository-#{Ecto.UUID.generate()}")

File.mkdir_p!(repository_root)
Application.put_env(:stateagent, :repository_root, repository_root)
ExUnit.after_suite(fn _result -> File.rm_rf!(repository_root) end)
