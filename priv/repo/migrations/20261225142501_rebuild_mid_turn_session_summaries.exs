defmodule Stateagent.Repo.Migrations.RebuildMidTurnSessionSummaries do
  use Ecto.Migration

  # `session_summaries` is a cache of the event log. Rows of sessions with an
  # error or a mid-turn context integration can hold a state the current rules
  # no longer give. Dropping them makes the next read rebuild them.
  def up do
    execute("""
    DELETE FROM session_summaries
    WHERE session_id IN (
      SELECT session_id FROM events
      WHERE type = 'error'
         OR (type IN ('context.integration.started', 'context.integration.completed', 'context.integration.failed')
             AND COALESCE(json_extract(payload, '$.trigger'), 'turn_end') <> 'turn_end')
    )
    """)
  end

  def down, do: :ok
end
