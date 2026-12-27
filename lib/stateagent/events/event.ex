defmodule Stateagent.Events.Event do
  @moduledoc """
  A single normalized event on the event spine.

  Every action in the system — session lifecycle, LLM request/response,
  streamed token deltas, tool calls/results, permission checks, errors —
  is captured as one of these. Raw wire payloads (the exact JSON sent to
  or received from an API, raw NDJSON lines from external harnesses) are
  stored verbatim inside `payload`.

  ## Ordering

  There is no separate per-session `seq` column: the global autoincrement
  `id` provides a total order across all sessions, and therefore a strict
  order within any one session. `Stateagent.Events.list_session/1` orders
  by `id`. If per-session dense sequence numbers are ever needed (e.g. for
  gap detection), a `seq` column can be added later without changing the
  public API.

  ## Fields

    * `id` - global autoincrement id (also the ordering key, see above)
    * `session_id` - the session this event belongs to
    * `type` - one of `Stateagent.Events.Event.types/0`
    * `payload` - arbitrary map, stored as JSON; raw wire data goes here verbatim
    * `at` - UTC timestamp (microsecond precision) captured at emit time
    * `event_id` - stable UUID assigned before persistence and publication
    * `causation_id` - `event_id` of the event that directly caused this one
    * `correlation_id` - stable identifier grouping one user-initiated turn
    * `provenance` - versioned actor/initiator/executor/runner envelope; NULL
      only for legacy producers and rows
  """

  use Ecto.Schema

  import Ecto.Changeset

  @types ~w(
    session.started
    session.ended
    workspace.resolved
    workspace.failed
    selection.requested
    selection.capabilities
    selection.validated
    selection.resolved
    selection.confirmation
    selection.rejected
    context.strategy.selected
    context.strategy.rejected
    context.integration.started
    context.integration.request
    context.integration.response
    context.integration.completed
    context.integration.failed
    context.integration.judge
    delegation.preference
    delegation.requested
    delegation.candidate_evaluated
    delegation.selected
    delegation.user_decided
    delegation.acknowledgement_required
    delegation.launched
    delegation.progressed
    delegation.continued
    delegation.cancelled
    delegation.failed
    delegation.completed
    turn.started
    turn.paused
    turn.extended
    turn.completed
    message.user
    llm.request
    llm.retry
    llm.response
    llm.token
    tool.call
    tool.result
    runner.raw
    os.spawned
    os.reaped
    permission.check
    browser.host.connected
    browser.host.disconnected
    browser.host.rejected
    browser.attachment.changed
    browser.request.started
    browser.request.completed
    browser.request.failed
    browser.artifact.stored
    browser.wire
    auth.check
    error
  )
  @actor_types ~w(user agent harness operator runner tool os unknown)

  @type t :: %__MODULE__{}

  schema "events" do
    field :session_id, :string
    field :type, :string
    field :payload, :map, default: %{}
    field :at, :utc_datetime_usec
    field :event_id, :string
    field :causation_id, :string
    field :correlation_id, :string
    field :provenance, :map
  end

  @doc "The known event type taxonomy, as strings."
  def types, do: @types

  @doc """
  Changeset for appending a new event. Events are append-only: there is
  intentionally no update/delete changeset.
  """
  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :session_id,
      :type,
      :payload,
      :at,
      :event_id,
      :causation_id,
      :correlation_id,
      :provenance
    ])
    |> validate_required([:session_id, :type, :payload, :at, :event_id])
    |> validate_inclusion(:type, @types)
    |> validate_provenance()
    |> unique_constraint(:event_id)
  end

  @doc "Returns normalized provenance, including an explicit marker for legacy events."
  def normalized_provenance(%__MODULE__{provenance: nil}) do
    %{
      "schema_version" => 1,
      "actor" => %{"type" => "unknown", "id" => "legacy"},
      "initiated_by" => %{"type" => "unknown", "id" => "legacy"},
      "legacy" => true
    }
  end

  def normalized_provenance(%__MODULE__{provenance: provenance}), do: provenance

  defp validate_provenance(changeset) do
    case get_field(changeset, :provenance) do
      nil ->
        changeset

      %{
        "schema_version" => 1,
        "actor" => %{"type" => actor_type, "id" => actor_id},
        "initiated_by" => %{"type" => initiator_type, "id" => initiator_id}
      }
      when actor_type in @actor_types and initiator_type in @actor_types and
             is_binary(actor_id) and is_binary(initiator_id) ->
        validate_optional_actors(changeset)

      _other ->
        add_error(changeset, :provenance, "must be a valid version 1 provenance envelope")
    end
  end

  defp validate_optional_actors(changeset) do
    provenance = get_field(changeset, :provenance)

    if Enum.all?(["executor", "runner"], fn key -> valid_optional_actor?(provenance[key]) end) do
      changeset
    else
      add_error(changeset, :provenance, "contains an invalid executor or runner actor")
    end
  end

  defp valid_optional_actor?(nil), do: true

  defp valid_optional_actor?(%{"type" => type, "id" => id})
       when type in @actor_types and is_binary(id),
       do: true

  defp valid_optional_actor?(_actor), do: false
end
