defmodule Stateagent.Browser.Artifacts do
  @moduledoc """
  Minimal immutable persistence for Phase-0 browser screenshots.

  Evidence is retained indefinitely for the feasibility probe. This context has
  no update or delete API; a reviewed retention policy can add lifecycle
  management later without weakening artifact references already in events.
  """

  alias Ecto.Multi
  alias Stateagent.Browser.Artifact
  alias Stateagent.Events
  alias Stateagent.Events.Sessions
  alias Stateagent.Repo

  def store(attrs) when is_map(attrs) do
    %Artifact{}
    |> Artifact.changeset(attrs)
    |> Repo.insert()
  end

  def get(ref) when is_binary(ref), do: Repo.get_by(Artifact, artifact_ref: ref)

  def store_with_event(attrs, {session_id, type, payload, opts}) do
    multi =
      Multi.new()
      # The base must be read before the event exists, as in `Events.emit/4`.
      |> Multi.run(:base, fn _repo, _changes ->
        {:ok, Sessions.materialized_summary(session_id)}
      end)
      |> Multi.insert(:artifact, Artifact.changeset(%Artifact{}, attrs))
      |> Multi.insert(:event, Events.event_changeset(session_id, type, payload, opts))
      |> Multi.run(:summary, fn _repo, %{base: base, event: event} ->
        {:ok, Sessions.write_applied(base, event)}
      end)

    case Repo.transaction(multi) do
      {:ok, %{artifact: artifact, event: event}} ->
        :ok = Events.publish_committed([event])
        {:ok, artifact, event}

      {:error, _operation, reason, _changes} ->
        {:error, reason}
    end
  end
end
