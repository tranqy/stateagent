defmodule Stateagent.Delegation.PreferenceRecord do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "delegation_preferences" do
    field :scope, :string
    field :scope_id, :string
    field :policy, :map
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(record, attrs) do
    record
    |> cast(attrs, [:scope, :scope_id, :policy])
    |> validate_required([:scope, :scope_id, :policy])
    |> validate_inclusion(:scope, ~w(global project persona))
    |> unique_constraint([:scope, :scope_id])
  end
end
