defmodule Stateagent.Repo do
  use Ecto.Repo,
    otp_app: :stateagent,
    adapter: Ecto.Adapters.SQLite3
end
