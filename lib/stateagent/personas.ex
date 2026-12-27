defmodule Stateagent.Personas do
  @moduledoc """
  The durable Personas domain.

  Personas are workspace-global configuration, managed like projects with
  plain Ecto CRUD: every project sees every persona. Sessions snapshot the
  full persona text at start, so personas are safe to edit or delete between
  sessions; no session reads live persona rows mid-dispatch.

  Save-time validation: harness ids referenced by persona-scoped preferences
  are verified against the current capability profiles when personas and their
  preferences are saved in Observatory (see `validate_harness_ids/2`), so an
  unknown harness fails early instead of mid-dispatch.
  """

  import Ecto.Query, only: [from: 2]

  alias Stateagent.Delegation.CapabilityProfile
  alias Stateagent.Delegation.CapabilitySnapshot
  alias Stateagent.Personas.Persona
  alias Stateagent.Repo

  @doc "Lists personas in stable name/id order."
  def list_personas do
    Repo.all(from persona in Persona, order_by: [asc: persona.name, asc: persona.id])
  end

  @doc "Gets a persona by id, raising when it does not exist."
  def get_persona!(id), do: Repo.get!(Persona, id)

  @doc "Gets a persona by id, returning nil when it does not exist."
  def get_persona(id), do: Repo.get(Persona, id)

  @doc "Creates a persona."
  def create_persona(attrs \\ %{}) do
    %Persona{}
    |> Persona.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Updates a persona."
  def update_persona(%Persona{} = persona, attrs) do
    persona
    |> Persona.changeset(attrs)
    |> Repo.update()
  end

  @doc "Deletes a persona. Safe mid-flight because sessions hold full-text snapshots."
  def delete_persona(%Persona{} = persona), do: Repo.delete(persona)

  @doc "Returns a persona changeset for forms and validation."
  def change_persona(%Persona{} = persona, attrs \\ %{}), do: Persona.changeset(persona, attrs)

  @doc """
  Validates harness ids against capability profiles at save time.

  `ids` are public `HarnessIdentity.id` values referenced by persona-scoped
  preferences (preferred/avoided choices). `profiles` accepts either a
  `%CapabilitySnapshot{}` or a list of `%CapabilityProfile{}`. Returns
  `:ok`, or `{:error, {:unknown_harness_ids, unknown}}` with the offending
  ids sorted and deduplicated.

  Observatory save flows call this to fail early with a form error rather
  than letting an unknown harness surface as a mid-dispatch failure.
  """
  @spec validate_harness_ids([term()], CapabilitySnapshot.t() | [CapabilityProfile.t()]) ::
          :ok | {:error, {:unknown_harness_ids, [String.t()]}}
  def validate_harness_ids(ids, %CapabilitySnapshot{profiles: profiles}),
    do: validate_harness_ids(ids, profiles)

  def validate_harness_ids(ids, profiles) when is_list(ids) and is_list(profiles) do
    known = MapSet.new(profiles, & &1.identity.id)

    unknown =
      ids
      |> MapSet.new()
      |> MapSet.difference(known)
      |> MapSet.to_list()
      |> Enum.sort()

    if unknown == [], do: :ok, else: {:error, {:unknown_harness_ids, unknown}}
  end

  @doc """
  Resolves the harness ids the current capability profiles know about.

  Runs runner capability discovery once; callers that already hold a
  `%CapabilitySnapshot{}` should pass its profiles to `validate_harness_ids/2`
  directly instead.
  """
  @spec current_harness_ids() :: {:ok, [String.t()]} | {:error, term()}
  def current_harness_ids do
    case CapabilitySnapshot.resolve() do
      {:ok, snapshot} -> {:ok, Enum.map(snapshot.profiles, & &1.identity.id)}
      {:error, reason} -> {:error, reason}
    end
  end
end
