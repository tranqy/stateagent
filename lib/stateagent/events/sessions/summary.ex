defmodule Stateagent.Events.Sessions.Summary do
  @moduledoc """
  The materialized per-session summary row (`session_summaries` table).

  A pure materialization of one session's event log — the same fold
  `Stateagent.Events.Sessions.apply_event/2` applies live — kept
  transactional with the event insert that produced it. The log remains
  the only source of truth: rows are rebuildable from events at any time
  and carry no state the log does not.

  `to_summary/1` / `from_summary/1` convert between the row and the plain
  summary map shape (`Sessions.summary()`) used by the folds and the
  Observatory LiveViews.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Stateagent.Events.Sessions

  @primary_key false
  schema "session_summaries" do
    field :session_id, :string, primary_key: true
    field :started_at, :utc_datetime_usec
    field :last_event_at, :utc_datetime_usec
    field :last_event_id, :integer
    field :event_count, :integer, default: 0
    field :state, :string, default: "running"
    field :context_strategy, :string
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
  end

  @type t :: %__MODULE__{}

  @doc "Converts a materialized row into the fold summary shape."
  @spec to_summary(t()) :: Sessions.summary()
  def to_summary(%__MODULE__{} = row) do
    %{
      session_id: row.session_id,
      started_at: row.started_at,
      last_event_at: row.last_event_at,
      last_event_id: row.last_event_id,
      event_count: row.event_count,
      state: Sessions.decode_state(row.state),
      context_strategy: row.context_strategy,
      input_tokens: row.input_tokens,
      output_tokens: row.output_tokens
    }
  end

  @doc """
  Changeset that writes a fold summary shape into a row (insert or replace
  on `session_id` conflict).
  """
  @spec changeset(t() | %__MODULE__{}, Sessions.summary()) :: Ecto.Changeset.t()
  def changeset(row \\ %__MODULE__{}, summary)

  def changeset(%__MODULE__{} = row, summary) when is_map(summary) do
    cast(
      row,
      %{
        session_id: summary.session_id,
        started_at: summary.started_at,
        last_event_at: summary.last_event_at,
        last_event_id: summary.last_event_id,
        event_count: summary.event_count,
        state: Sessions.encode_state(summary.state),
        context_strategy: summary.context_strategy,
        input_tokens: summary.input_tokens,
        output_tokens: summary.output_tokens
      },
      __schema__(:fields)
    )
    |> validate_required([
      :session_id,
      :started_at,
      :last_event_at,
      :last_event_id,
      :event_count,
      :state
    ])
  end
end
