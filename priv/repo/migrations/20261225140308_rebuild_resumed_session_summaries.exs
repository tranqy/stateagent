defmodule Stateagent.Repo.Migrations.RebuildResumedSessionSummaries do
  use Ecto.Migration

  # `session_summaries` is a cache of the event log. Rows of sessions that were
  # resumed, or that failed while tokens were still buffered, can hold a wrong
  # state. Dropping them makes the next read rebuild them from the log.
  def up do
    execute("""
    DELETE FROM session_summaries
    WHERE session_id IN (
      SELECT session_id FROM events
      WHERE type = 'error'
         OR (type = 'session.started' AND json_extract(payload, '$.resumed') = 1)
    )
    """)
  end

  def down, do: :ok
end
