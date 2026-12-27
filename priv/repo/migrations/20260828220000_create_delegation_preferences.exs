defmodule Stateagent.Repo.Migrations.CreateDelegationPreferences do
  use Ecto.Migration

  def change do
    create table(:delegation_preferences) do
      add :scope, :string, null: false
      add :scope_id, :string, null: false
      add :policy, :map, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:delegation_preferences, [:scope, :scope_id])
  end
end
