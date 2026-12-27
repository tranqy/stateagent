defmodule Stateagent.Repo.Migrations.CreateSessionSummaries do
  use Ecto.Migration

  @doc """
  Materialized per-session counters for the Observatory session index.

  The log stays the only source of truth: each row is a pure fold of one
  session's events (the same fold `Sessions.apply_event/2` applies live),
  kept transactional with the event insert that produced it. Rows are
  rebuildable from the log at any time and are lazily backfilled for
  sessions that predate this table — never authoritative.
  """
  def change do
    create table(:session_summaries, primary_key: false) do
      add :session_id, :string, null: false, primary_key: true
      add :started_at, :utc_datetime_usec, null: false
      add :last_event_at, :utc_datetime_usec, null: false
      add :last_event_id, :integer, null: false
      add :event_count, :integer, null: false, default: 0
      add :state, :string, null: false, default: "running"
      add :context_strategy, :string
      add :input_tokens, :integer, null: false, default: 0
      add :output_tokens, :integer, null: false, default: 0
    end
  end
end
