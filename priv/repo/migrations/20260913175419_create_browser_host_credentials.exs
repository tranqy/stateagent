defmodule Stateagent.Repo.Migrations.CreateBrowserHostCredentials do
  use Ecto.Migration

  def change do
    create table(:browser_host_credentials) do
      add :host_id, :string, null: false
      add :credential_hash, :binary, null: false
      add :revoked, :boolean, null: false, default: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:browser_host_credentials, [:host_id])
  end
end
