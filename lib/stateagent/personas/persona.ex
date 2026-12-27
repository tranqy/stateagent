defmodule Stateagent.Personas.Persona do
  @moduledoc """
  A durable, workspace-global top-level agent persona.

  Personas are plain configuration managed in Observatory; sessions snapshot
  the full persona text at start, so hard deletes are replay-safe. Harness
  ids referenced by persona-scoped preferences are validated at save time
  (see `Stateagent.Personas.validate_harness_ids/2`), not at dispatch.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Stateagent.Tools

  @type composition :: :layer | :replace

  @type t :: %__MODULE__{}

  schema "personas" do
    field :name, :string
    field :description, :string
    field :prompt, :string
    field :composition, Ecto.Enum, values: [:layer, :replace], default: :layer
    field :tool_allowlist, {:array, :string}, default: []
    field :permission_mode_id, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(persona, attrs) do
    persona
    |> cast(attrs, [
      :name,
      :description,
      :prompt,
      :composition,
      :tool_allowlist,
      :permission_mode_id
    ])
    |> update_change(:name, &trim/1)
    |> update_change(:description, &trim/1)
    |> update_change(:prompt, &trim/1)
    |> normalize_permission_mode_id()
    |> validate_required([:name, :prompt])
    |> validate_length(:name, min: 1, max: 255)
    |> normalize_allowlist()
    |> validate_allowlist()
    |> unique_constraint(:name)
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value

  # Observatory forms submit "" for the optional permission-mode picker.
  defp normalize_permission_mode_id(changeset) do
    case fetch_change(changeset, :permission_mode_id) do
      {:ok, value} when is_binary(value) and value == "" ->
        put_change(changeset, :permission_mode_id, nil)

      {:ok, value} when is_binary(value) ->
        put_change(changeset, :permission_mode_id, String.trim(value))

      _other ->
        changeset
    end
  end

  # The {:array, :string} cast already rejects non-lists and non-string
  # elements and trims submitted values; this keeps stored allowlists
  # blank-free and duplicate-free for every changeset path.
  defp normalize_allowlist(changeset) do
    update_change(changeset, :tool_allowlist, fn
      tools when is_list(tools) ->
        tools
        |> Enum.map(fn
          tool when is_binary(tool) -> String.trim(tool)
          tool -> tool
        end)
        |> Enum.reject(&(&1 == "" or is_nil(&1)))
        |> Enum.uniq()

      tools ->
        tools
    end)
  end

  # A name that matches no tool would silently leave the session without it.
  # The whole field is checked, not just a change, so an old persona with such
  # a name has to be fixed the next time it is saved.
  defp validate_allowlist(changeset) do
    case (get_field(changeset, :tool_allowlist) || []) -- Tools.names() do
      [] ->
        changeset

      unknown ->
        add_error(changeset, :tool_allowlist, "has unknown tools: #{Enum.join(unknown, ", ")}")
    end
  end
end
