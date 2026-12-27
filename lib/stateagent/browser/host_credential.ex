defmodule Stateagent.Browser.HostCredential do
  @moduledoc """
  Durable browser-host identity: the SHA-256 hash of the bearer credential a
  paired host presents on reconnect, so broker restarts do not orphan paired
  extensions. Only hashes are stored — the bearer credential itself never
  reaches disk or the event spine.
  """

  use Ecto.Schema

  schema "browser_host_credentials" do
    field :host_id, :string
    field :credential_hash, :binary
    field :revoked, :boolean, default: false

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(host_credential, attrs) do
    host_credential
    |> Ecto.Changeset.cast(attrs, [:host_id, :credential_hash, :revoked])
    |> Ecto.Changeset.validate_required([:host_id, :credential_hash, :revoked])
    |> Ecto.Changeset.unique_constraint(:host_id)
  end
end
