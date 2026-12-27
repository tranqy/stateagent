defmodule Stateagent.Repo.Migrations.AddEventProvenance do
  use Ecto.Migration

  def change do
    alter table(:events) do
      add :event_id, :string
      add :causation_id, :string
      add :correlation_id, :string
      add :provenance, :map
    end

    create unique_index(:events, [:event_id])
    create index(:events, [:causation_id])
    create index(:events, [:correlation_id])
  end
end
