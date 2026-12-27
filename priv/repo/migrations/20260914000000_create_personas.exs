defmodule Stateagent.Repo.Migrations.CreatePersonas do
  use Ecto.Migration

  def change do
    create table(:personas) do
      add :name, :string, null: false
      add :description, :string
      add :prompt, :text, null: false
      add :composition, :string, null: false, default: "layer"
      add :tool_allowlist, {:array, :string}, null: false, default: []
      add :permission_mode_id, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:personas, [:name])
  end
end
