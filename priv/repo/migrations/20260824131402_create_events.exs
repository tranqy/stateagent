defmodule Stateagent.Repo.Migrations.CreateEvents do
  use Ecto.Migration

  def change do
    create table(:events) do
      add :session_id, :string, null: false
      add :type, :string, null: false
      add :payload, :map, null: false, default: %{}
      add :at, :utc_datetime_usec, null: false
    end

    create index(:events, [:session_id])
    create index(:events, [:type])
  end
end
