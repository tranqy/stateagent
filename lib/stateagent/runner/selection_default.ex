defmodule Stateagent.Runner.SelectionDefault do
  @moduledoc """
  Durable harness- or runner-level defaults using runner-scoped public ids.

  Harness defaults are stored per runner because capability ids are never
  comparable across runners. A runner-specific row can override that baseline
  without rewriting it.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @scopes ~w(harness runner)

  @type t :: %__MODULE__{}

  schema "runner_selection_defaults" do
    field :scope, :string
    field :runner_id, :string
    field :model_id, :string
    field :permission_mode_id, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(default, attrs) do
    default
    |> cast(attrs, [:scope, :runner_id, :model_id, :permission_mode_id], empty_values: [])
    |> validate_required([:scope, :runner_id])
    |> validate_inclusion(:scope, @scopes)
    |> validate_id(:runner_id, false)
    |> validate_id(:model_id, true)
    |> validate_id(:permission_mode_id, true)
    |> unique_constraint([:scope, :runner_id])
  end

  defp validate_id(changeset, field, optional?) do
    validate_change(changeset, field, fn ^field, value ->
      cond do
        optional? and is_nil(value) -> []
        is_binary(value) and String.trim(value) != "" -> []
        true -> [{field, "must be a non-empty public id"}]
      end
    end)
  end
end
