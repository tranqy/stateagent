defmodule Stateagent.Repo.Migrations.CreateProjects do
  use Ecto.Migration

  def change do
    create table(:projects) do
      add :name, :string, null: false
      add :folder_path, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:projects, [:folder_path])
  end
end
