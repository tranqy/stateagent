defmodule StateagentWeb.Observatory.PreferenceForm do
  @moduledoc """
  Edits a delegation preference through a form that shows only part of it.

  The routing forms offer one harness per choice, but a saved preference can
  hold several, each limited to some models. Everything a form does not show is
  carried over from the saved preference and listed by `kept_choices/1`.
  """
  use Phoenix.Component

  alias Stateagent.Delegation.Preference

  @doc "The one harness of a choice map that the form shows, or an empty string."
  @spec shown_harness(map()) :: String.t()
  def shown_harness(choices), do: choices |> Map.keys() |> Enum.min(fn -> "" end)

  @doc "Applies the submitted harness to the saved choices, changing only the shown entry."
  @spec edit_choice(map(), String.t() | nil) :: map()
  def edit_choice(saved, selected) do
    selected = selected || ""
    shown = shown_harness(saved)

    cond do
      selected == shown -> saved
      selected == "" -> Map.delete(saved, shown)
      true -> saved |> Map.delete(shown) |> Map.put(selected, [])
    end
  end

  @doc "A priority's form value. Saved preferences come back with string keys."
  @spec priority(map(), :cost | :speed | :quality) :: String.t()
  def priority(priorities, key),
    do: to_string(priorities[key] || priorities[Atom.to_string(key)] || "normal")

  attr :id, :string, required: true
  attr :preference, Preference, required: true

  @doc "Lists the saved entries the form cannot show; renders nothing when there are none."
  def kept_choices(assigns) do
    assigns = assign(assigns, :kept, kept(assigns.preference))

    ~H"""
    <div
      :if={@kept != []}
      id={@id}
      class="rounded-lg border border-base-300 bg-base-200/40 p-3 text-xs"
    >
      <p class="font-medium">Also in the saved policy</p>
      <p class="mt-1 text-base-content/60">
        These lists can't show every harness or model limit. Saving keeps the entries below unless you change that harness in its list.
      </p>
      <ul class="mt-2 space-y-1 break-words font-mono">
        <li :for={choice <- @kept}>{choice}</li>
      </ul>
    </div>
    """
  end

  defp kept(preference) do
    for {label, choices} <- [
          {"Force", preference.forced},
          {"Prefer", preference.preferred},
          {"Avoid", preference.avoided},
          {"Disallow", preference.disallowed}
        ],
        {harness, models} <- Enum.sort(choices),
        harness != shown_harness(choices) or models != [] do
      models = if models == [], do: "all models", else: Enum.join(models, ", ")
      "#{label} #{harness}: #{models}"
    end
  end
end
