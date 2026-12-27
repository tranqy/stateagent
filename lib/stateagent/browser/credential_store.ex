defmodule Stateagent.Browser.CredentialStore do
  @moduledoc """
  Persistence boundary for browser-host credentials: hashed at rest, keyed by
  host id. Surviving a broker restart is the whole point — a paired extension
  must reconnect transparently after a dev-server restart instead of retrying
  an orphaned credential forever.
  """

  alias Stateagent.Browser.HostCredential
  alias Stateagent.Repo

  import Ecto.Query, only: [from: 2]

  @doc "Persists (or refreshes) the credential hash for a host. Revocations are cleared on fresh pairing."
  def put_host(host_id, credential_hash) do
    %HostCredential{}
    |> HostCredential.changeset(%{
      host_id: host_id,
      credential_hash: credential_hash,
      revoked: false
    })
    |> Repo.insert(
      on_conflict: {:replace, [:credential_hash, :revoked, :updated_at]},
      conflict_target: :host_id
    )
  end

  @doc "Marks a host revoked so its credential cannot outlive revocation."
  def mark_revoked(host_id) do
    Repo.update_all(
      from(h in HostCredential, where: h.host_id == ^host_id),
      set: [revoked: true, updated_at: now()]
    )

    :ok
  end

  @doc "Loads every persisted host for broker boot."
  def list_hosts, do: Repo.all(HostCredential)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
