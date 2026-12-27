defmodule Stateagent.Repo.Migrations.AddEventsPartialIndex do
  use Ecto.Migration

  @doc """
  Partial index over non-token events per session, ordered by persisted id.

  Token-excluded reads (the raw feed's tokenless pages, live catch-up
  ranges) previously scanned full payload rows just to filter them. The
  `id` column is redundant in a SQLite index (the rowid rides along), but
  is spelled out to match the `(session_id, id)` seek the cursor queries ask
  for.
  """
  def change do
    create index(
             :events,
             [:session_id, :id],
             where: "type != 'llm.token'",
             name: :events_session_id_non_token_index
           )
  end
end
