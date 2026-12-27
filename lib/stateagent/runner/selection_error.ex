defmodule Stateagent.Runner.SelectionError do
  @moduledoc """
  Stable, actionable validation failure for model or permission selection.

  `requested` and `available` contain runner-scoped public ids, never rewritten
  provider values. Provider-specific diagnostics may be retained in `details`.
  """

  defexception [
    :code,
    :message,
    :kind,
    :runner_id,
    :requested,
    :availability,
    available: [],
    details: %{}
  ]

  @type code ::
          :capabilities_unknown
          | :capabilities_unavailable
          | :capabilities_stale
          | :unsupported_selection
          | :selection_unknown
          | :selection_unavailable
          | :selection_stale
          | :selection_required
          | :invalid_selection

  @type t :: %__MODULE__{
          code: code(),
          message: String.t(),
          kind: :model | :permission_mode,
          runner_id: String.t(),
          requested: String.t() | nil,
          availability: atom() | nil,
          available: [String.t()],
          details: map()
        }

  @doc false
  def build(code, attrs) do
    attrs = Map.new(attrs)
    struct!(__MODULE__, Map.put(attrs, :code, code) |> Map.put(:message, message(code, attrs)))
  end

  defp message(:capabilities_unknown, attrs),
    do: "#{kind(attrs)} capabilities for runner #{runner(attrs)} are unknown"

  defp message(:capabilities_unavailable, attrs),
    do: "#{kind(attrs)} capabilities for runner #{runner(attrs)} are unavailable"

  defp message(:capabilities_stale, attrs),
    do: "#{kind(attrs)} capabilities for runner #{runner(attrs)} are stale and must be refreshed"

  defp message(:unsupported_selection, attrs),
    do:
      "#{inspect(attrs[:requested])} is not a supported #{kind(attrs)} for runner #{runner(attrs)}"

  defp message(:selection_unknown, attrs),
    do: "#{inspect(attrs[:requested])} has unknown availability for runner #{runner(attrs)}"

  defp message(:selection_unavailable, attrs),
    do: "#{inspect(attrs[:requested])} is unavailable for runner #{runner(attrs)}"

  defp message(:selection_stale, attrs),
    do: "#{inspect(attrs[:requested])} is stale for runner #{runner(attrs)}"

  defp message(:selection_required, attrs),
    do: "no #{kind(attrs)} selection or fallback was provided for runner #{runner(attrs)}"

  defp message(:invalid_selection, attrs),
    do: "invalid #{kind(attrs)} selection for runner #{runner(attrs)}"

  defp kind(attrs), do: attrs |> Map.get(:kind) |> to_string() |> String.replace("_", " ")
  defp runner(attrs), do: Map.get(attrs, :runner_id)
end
