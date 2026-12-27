defmodule Stateagent.Repo.Migrations.CreateRunnerSelectionDefaults do
  use Ecto.Migration

  def change do
    create table(:runner_selection_defaults) do
      add :scope, :string, null: false
      add :runner_id, :string, null: false
      add :model_id, :string
      add :permission_mode_id, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:runner_selection_defaults, [:scope, :runner_id])
  end
end
