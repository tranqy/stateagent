defmodule Stateagent.Browser.Artifact do
  @moduledoc "Immutable screenshot evidence persisted outside event JSON."

  use Ecto.Schema
  import Ecto.Changeset

  schema "browser_artifacts" do
    field :artifact_ref, :string
    field :host_id, :string
    field :connection_generation, :string
    field :session_id, :string
    field :request_id, :string
    field :causation_id, :string
    field :media_type, :string
    field :byte_size, :integer
    field :sha256, :string
    field :width, :integer
    field :height, :integer
    field :bytes, :binary
    timestamps(updated_at: false, type: :utc_datetime_usec)
  end

  def changeset(artifact, attrs) do
    artifact
    |> cast(attrs, [
      :artifact_ref,
      :host_id,
      :connection_generation,
      :session_id,
      :request_id,
      :causation_id,
      :media_type,
      :byte_size,
      :sha256,
      :width,
      :height,
      :bytes
    ])
    |> validate_required([
      :artifact_ref,
      :host_id,
      :connection_generation,
      :session_id,
      :request_id,
      :causation_id,
      :media_type,
      :byte_size,
      :sha256,
      :width,
      :height,
      :bytes
    ])
    |> unique_constraint(:artifact_ref)
  end
end
