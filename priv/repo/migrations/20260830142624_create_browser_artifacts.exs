defmodule Stateagent.Repo.Migrations.CreateBrowserArtifacts do
  use Ecto.Migration

  def change do
    create table(:browser_artifacts) do
      add :artifact_ref, :string, null: false
      add :host_id, :string, null: false
      add :connection_generation, :string, null: false
      add :session_id, :string, null: false
      add :request_id, :string, null: false
      add :causation_id, :string, null: false
      add :media_type, :string, null: false
      add :byte_size, :integer, null: false
      add :sha256, :string, null: false
      add :width, :integer, null: false
      add :height, :integer, null: false
      add :bytes, :binary, null: false

      timestamps(updated_at: false, type: :utc_datetime_usec)
    end

    create unique_index(:browser_artifacts, [:artifact_ref])
    create index(:browser_artifacts, [:sha256])
    create index(:browser_artifacts, [:session_id, :request_id])
  end
end
