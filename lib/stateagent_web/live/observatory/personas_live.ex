defmodule StateagentWeb.Observatory.PersonasLive do
  @moduledoc """
  Observatory CRUD for durable, workspace-global personas,
  managed like projects, plus each persona's soft-signal routing
  preferences with save-time harness-id validation
  (`Stateagent.Personas.validate_harness_ids/2` — fail early in
  Observatory, never mid-dispatch).

  Like the Projects surface, this page never writes session lifecycle
  events: personas are configuration that sessions snapshot at start.
  """

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components
  import StateagentWeb.Observatory.PreferenceForm

  alias Stateagent.Delegation.{CapabilitySnapshot, Preference, Preferences}
  alias Stateagent.Diagnostics
  alias Stateagent.Personas
  alias Stateagent.Personas.Persona
  alias Stateagent.Runner.Catalog
  alias Stateagent.Tools

  @impl true
  def mount(_params, _session, socket) do
    personas = Personas.list_personas()
    {snapshot, profiles} = capability_snapshot()

    {:ok,
     socket
     |> assign(:page_title, "Personas")
     |> assign(:persona_count, length(personas))
     |> assign(:capability_snapshot, snapshot)
     |> assign(:harness_options, harness_options(profiles))
     |> assign(:preference_error, nil)
     |> assign_form(%Persona{})
     |> assign_preference_form(%Persona{id: nil}, nil)
     |> stream(:personas, personas)}
  end

  @impl true
  def handle_event("new_persona", _params, socket) do
    {:noreply,
     socket
     |> assign(:preference_error, nil)
     |> assign_form(%Persona{})
     |> assign_preference_form(%Persona{id: nil}, nil)}
  end

  def handle_event("edit_persona", %{"id" => id}, socket) do
    case Personas.get_persona(id) do
      nil ->
        {:noreply, socket |> refresh_personas() |> put_flash(:error, "Persona no longer exists.")}

      persona ->
        {:noreply,
         socket
         |> assign(:preference_error, nil)
         |> assign_form(persona)
         |> assign_preference_form(persona, fetch_persona_preference(persona))}
    end
  end

  def handle_event("validate_persona", %{"persona" => params}, socket) do
    changeset =
      socket.assigns.editing_persona
      |> Personas.change_persona(parse_allowlist_param(params))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :persona_form, to_form(changeset))}
  end

  def handle_event("save_persona", %{"persona" => params}, socket) do
    params = parse_allowlist_param(params)

    case persist_persona(socket.assigns.editing_persona, params) do
      {:ok, persona} ->
        message =
          if socket.assigns.editing_persona.id, do: "Persona updated.", else: "Persona created."

        {:noreply,
         socket
         |> stream_insert(:personas, persona)
         |> assign(:persona_count, persona_count_after_save(socket, persona))
         |> assign_form(persona)
         |> assign_preference_form(persona, fetch_persona_preference(persona))
         |> put_flash(:info, message)}

      {:error, changeset} ->
        {:noreply, assign(socket, :persona_form, to_form(changeset))}
    end
  end

  def handle_event("delete_persona", %{"id" => id}, socket) do
    case Personas.get_persona(id) do
      nil ->
        {:noreply, socket |> refresh_personas() |> put_flash(:error, "Persona no longer exists.")}

      persona ->
        {:ok, deleted} = Personas.delete_persona(persona)

        socket =
          socket
          |> stream_delete(:personas, deleted)
          |> assign(:persona_count, max(socket.assigns.persona_count - 1, 0))
          |> put_flash(
            :info,
            "Persona deleted. Existing sessions keep their full-text snapshot."
          )

        socket =
          if socket.assigns.editing_persona.id == deleted.id,
            do:
              socket
              |> assign_form(%Persona{})
              |> assign_preference_form(%Persona{id: nil}, nil),
            else: socket

        {:noreply, socket}
    end
  end

  def handle_event("validate_persona_preference", %{"persona_preference" => params}, socket) do
    {:noreply, assign_preference_form(socket, socket.assigns.editing_persona, params)}
  end

  def handle_event("save_persona_preference", %{"persona_preference" => params}, socket) do
    persona = socket.assigns.editing_persona
    saved = socket.assigns.saved_preference

    if is_nil(persona.id) do
      {:noreply, save_preference_error(socket, "Save the persona before its routing signals.")}
    else
      with {:ok, preference} <- build_persona_preference(persona, params, saved),
           {:ok, profiles} <- current_profiles(socket),
           :ok <- Personas.validate_harness_ids(chosen_harness_ids(preference, saved), profiles),
           {:ok, preference} <- Preferences.put(preference) do
        {:noreply,
         socket
         |> assign(:preference_error, nil)
         |> assign_preference_form(persona, preference)
         |> put_flash(:info, "Persona routing signals saved.")}
      else
        {:error, {:unknown_harness_ids, unknown}} ->
          {:noreply, save_preference_error(socket, unknown_harness_message(unknown))}

        {:error, reason} ->
          {:noreply,
           save_preference_error(
             socket,
             Diagnostics.format_error(reason, "Could not save persona routing signals")
           )}
      end
    end
  end

  # -- persona form ----------------------------------------------------------

  defp persist_persona(%Persona{id: nil}, params), do: Personas.create_persona(params)
  defp persist_persona(%Persona{} = persona, params), do: Personas.update_persona(persona, params)

  defp persona_count_after_save(socket, %Persona{id: id}) do
    if socket.assigns.editing_persona.id == id,
      do: socket.assigns.persona_count,
      else: socket.assigns.persona_count + 1
  end

  defp assign_form(socket, persona) do
    socket
    |> assign(:editing_persona, persona)
    |> assign(:persona_form, to_form(Personas.change_persona(persona)))
  end

  # The allowlist is submitted as one comma/newline-separated string and
  # handed to the changeset as the {:array, :string} list it casts.
  defp parse_allowlist_param(%{"tool_allowlist" => text} = params) when is_binary(text) do
    list =
      text
      |> String.split([",", "\n"])
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    Map.put(params, "tool_allowlist", list)
  end

  defp parse_allowlist_param(params), do: params

  defp allowlist_text(form) do
    case form.params["tool_allowlist"] do
      value when is_list(value) -> Enum.join(value, ", ")
      value when is_binary(value) -> value
      _other -> Enum.join(form.data.tool_allowlist || [], ", ")
    end
  end

  # -- persona preference form (soft signals only) ---------------

  defp build_persona_preference(persona, params, saved) do
    Preference.new(%{
      scope: :persona,
      scope_id: Integer.to_string(persona.id),
      routing_mode: blank_to_nil(params["routing_mode"]),
      preferred: edit_choice(saved.preferred, params["preferred_harness"]),
      avoided: edit_choice(saved.avoided, params["avoided_harness"]),
      priorities: preference_priorities(params)
    })
  end

  defp assign_preference_form(socket, persona, nil),
    do: assign_preference_form(socket, persona, %Preference{scope: :persona})

  defp assign_preference_form(socket, persona, preference)
       when is_struct(preference, Preference) do
    socket
    |> assign(:saved_preference, preference)
    |> assign_preference_form(persona, preference_form_params(preference))
  end

  defp assign_preference_form(socket, _persona, params) when is_map(params) do
    assign(socket, :preference_form, to_form(params, as: :persona_preference))
  end

  defp preference_form_params(preference) do
    %{
      "routing_mode" => routing_mode_value(preference.routing_mode),
      "preferred_harness" => shown_harness(preference.preferred),
      "avoided_harness" => shown_harness(preference.avoided),
      "cost" => priority(preference.priorities, :cost),
      "speed" => priority(preference.priorities, :speed),
      "quality" => priority(preference.priorities, :quality)
    }
  end

  defp routing_mode_value(nil), do: ""
  defp routing_mode_value(mode), do: Atom.to_string(mode)

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp preference_priorities(params) do
    Map.new([:cost, :speed, :quality], fn key ->
      {key, Map.get(params, Atom.to_string(key), "normal")}
    end)
  end

  # Only what this save adds. A kept entry whose runner has since been removed
  # must not block the edits that clear it.
  defp chosen_harness_ids(%Preference{} = preference, saved) do
    Map.keys(Map.drop(preference.preferred, Map.keys(saved.preferred))) ++
      Map.keys(Map.drop(preference.avoided, Map.keys(saved.avoided)))
  end

  defp save_preference_error(socket, message) do
    assign(socket, :preference_error, message)
  end

  defp unknown_harness_message(unknown) do
    "Unknown harness #{Enum.join(unknown, ", ")}. Install the runner or clear the choice — " <>
      "persona signals are validated at save time so they never fail mid-dispatch."
  end

  # -- capability discovery (same loader seam as DelegationLive) --------------

  defp capability_snapshot do
    loader = Application.get_env(:stateagent, :observatory_capability_loader, Catalog)

    case CapabilitySnapshot.resolve(capability_loader: loader) do
      {:ok, snapshot} ->
        {snapshot, snapshot.profiles}

      {:error, _reason} ->
        snapshot = %CapabilitySnapshot{
          profiles: [],
          models: %{},
          fingerprint: "unavailable",
          evidence: %{}
        }

        {snapshot, []}
    end
  end

  defp current_profiles(_socket) do
    {_snapshot, profiles} = capability_snapshot()
    {:ok, profiles}
  end

  # A stored-but-invalid persona policy (older schema, manual edits) reads as
  # "no signals" instead of breaking the editor.
  defp fetch_persona_preference(persona) do
    case Preferences.get(:persona, Integer.to_string(persona.id)) do
      {:ok, %Preference{} = preference} -> preference
      _other -> nil
    end
  end

  defp harness_options(profiles) do
    Enum.map(profiles, &{&1.identity.label, &1.identity.id})
  end

  defp refresh_personas(socket) do
    personas = Personas.list_personas()

    socket
    |> assign(:persona_count, length(personas))
    |> stream(:personas, personas, reset: true)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:personas} />

      <header class="flex flex-wrap items-end justify-between gap-4">
        <div class="space-y-1">
          <p class="text-xs font-semibold uppercase tracking-[0.18em] text-primary">
            Top-level agent personas
          </p>
          <h1 class="text-2xl font-semibold tracking-tight">Personas</h1>
          <p class="max-w-2xl text-sm text-base-content/65">
            Workspace-global behavioral profiles. Every session snapshots its persona's full
            text at start, so editing or deleting here never rewrites history.
          </p>
        </div>
        <button id="new-persona" type="button" phx-click="new_persona" class="btn btn-outline btn-sm">
          <.icon name="hero-plus" class="size-4" /> New persona
        </button>
      </header>

      <div class="grid gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(20rem,0.72fr)]">
        <section class="overflow-hidden rounded-box border border-base-300 bg-base-100">
          <div class="flex items-center justify-between border-b border-base-300 px-4 py-3">
            <h2 class="text-sm font-semibold">Saved personas</h2>
            <span id="persona-count" class="badge badge-ghost badge-sm">{@persona_count}</span>
          </div>
          <div id="personas" phx-update="stream" class="divide-y divide-base-300">
            <div
              id="no-personas"
              class="hidden only:block p-8 text-center text-sm text-base-content/50"
            >
              No personas yet. Sessions run on the assembled runner default.
            </div>
            <article
              :for={{dom_id, persona} <- @streams.personas}
              id={dom_id}
              class="group flex flex-col gap-3 p-4 transition-colors hover:bg-base-200/50 sm:flex-row sm:items-center"
            >
              <div class="min-w-0 flex-1">
                <div class="flex flex-wrap items-center gap-2">
                  <h3 class="font-medium">{persona.name}</h3>
                  <span
                    id={"persona-composition-#{persona.id}"}
                    class="badge badge-outline badge-sm"
                  >
                    {persona.composition}
                  </span>
                  <span
                    :if={persona.tool_allowlist != []}
                    id={"persona-allowlist-#{persona.id}"}
                    class="badge badge-ghost badge-sm"
                    title={Enum.join(persona.tool_allowlist, ", ")}
                  >
                    {length(persona.tool_allowlist)} tools
                  </span>
                </div>
                <p :if={persona.description} class="mt-1 truncate text-xs text-base-content/55">
                  {persona.description}
                </p>
              </div>
              <div class="flex gap-2">
                <button
                  id={"edit-persona-#{persona.id}"}
                  type="button"
                  phx-click="edit_persona"
                  phx-value-id={persona.id}
                  class="btn btn-ghost btn-xs"
                >
                  Edit
                </button>
                <button
                  id={"delete-persona-#{persona.id}"}
                  type="button"
                  phx-click="delete_persona"
                  phx-value-id={persona.id}
                  data-confirm="Delete this persona? Existing sessions retain their full-text snapshot; new sessions cannot select it."
                  class="btn btn-ghost btn-xs text-error"
                >
                  Delete
                </button>
              </div>
            </article>
          </div>
        </section>

        <section
          id="persona-editor"
          class="h-fit space-y-4 rounded-box border border-base-300 bg-base-100 p-4 lg:sticky lg:top-4"
        >
          <div class="flex items-center gap-2">
            <.icon name="hero-user-circle" class="size-5 text-primary" />
            <h2 class="font-semibold">
              {if(@editing_persona.id, do: "Edit persona", else: "New persona")}
            </h2>
          </div>
          <.form
            for={@persona_form}
            id="persona-form"
            phx-change="validate_persona"
            phx-submit="save_persona"
            class="space-y-4"
          >
            <.input field={@persona_form[:name]} label="Name" placeholder="Careful reviewer" />
            <.input
              field={@persona_form[:description]}
              label="Description (optional)"
              placeholder="What this persona is for"
            />
            <.input
              type="textarea"
              field={@persona_form[:prompt]}
              label="Prompt"
              placeholder="The full persona text appended to (or replacing) the runner default…"
            />
            <.input
              type="select"
              field={@persona_form[:composition]}
              label="Composition"
              options={[
                {"Layer after runner default", "layer"},
                {"Replace runner default", "replace"}
              ]}
            />
            <.input
              type="text"
              field={@persona_form[:tool_allowlist]}
              value={allowlist_text(@persona_form)}
              label="Tool allowlist (optional)"
              placeholder="Comma-separated tool names — empty means no limit; needs the Native runner"
              aria-describedby="persona-tool-names"
            />
            <p id="persona-tool-names" class="text-xs leading-relaxed text-base-content/60">
              Valid names: <span class="font-mono">{Enum.join(Tools.names(), ", ")}</span>
            </p>
            <.input
              field={@persona_form[:permission_mode_id]}
              label="Permission mode (optional)"
              placeholder="Default permission-mode id for its sessions — blank means none"
            />
            <div class="flex justify-end gap-2">
              <button
                :if={@editing_persona.id}
                id="cancel-persona-edit"
                type="button"
                phx-click="new_persona"
                class="btn btn-ghost btn-sm"
              >Cancel</button>
              <.button variant="primary">{if(@editing_persona.id,
                do: "Save changes",
                else: "Create persona"
              )}</.button>
            </div>
          </.form>

          <div
            :if={@editing_persona.id}
            id="persona-preference-editor"
            class="space-y-3 rounded-box border border-base-300 bg-base-200/40 p-4"
          >
            <div class="flex items-center gap-2">
              <.icon name="hero-adjustments-horizontal" class="size-5 text-primary" />
              <h3 class="text-sm font-semibold">Routing signals</h3>
            </div>
            <p class="text-xs leading-relaxed text-base-content/60">
              Soft signals only — a persona can prefer and avoid harnesses but can never force or
              prohibit one, so persona editing stays out of permission-relevant configuration.
              Harness choices are validated against installed runners when you save.
            </p>
            <.form
              for={@preference_form}
              id="persona-preference-form"
              phx-change="validate_persona_preference"
              phx-submit="save_persona_preference"
              class="space-y-3"
            >
              <div class="grid gap-3 sm:grid-cols-2">
                <.input
                  type="select"
                  field={@preference_form[:routing_mode]}
                  label="Routing mode"
                  prompt="No override"
                  options={[
                    {"Automatic", "automatic"},
                    {"Ask first", "ask_first"},
                    {"Manual only", "manual_only"}
                  ]}
                />
                <div class="hidden sm:block" aria-hidden="true"></div>
                <.input
                  type="select"
                  field={@preference_form[:preferred_harness]}
                  label="Prefer harness"
                  prompt="No preference"
                  options={@harness_options}
                />
                <.input
                  type="select"
                  field={@preference_form[:avoided_harness]}
                  label="Avoid harness"
                  prompt="No avoidance"
                  options={@harness_options}
                />
              </div>
              <.kept_choices
                id="persona-preference-kept-choices"
                preference={@saved_preference}
              />
              <fieldset id="persona-preference-priorities" class="grid gap-3 sm:grid-cols-3">
                <legend class="text-sm font-medium">Priorities</legend>
                <.input
                  type="select"
                  field={@preference_form[:cost]}
                  label="Cost"
                  options={priority_options()}
                />
                <.input
                  type="select"
                  field={@preference_form[:speed]}
                  label="Speed"
                  options={priority_options()}
                />
                <.input
                  type="select"
                  field={@preference_form[:quality]}
                  label="Quality"
                  options={priority_options()}
                />
              </fieldset>
              <p
                :if={@preference_error}
                id="persona-preference-error"
                role="alert"
                class="rounded-lg border border-error/25 bg-error/10 px-3 py-2 text-sm text-error"
              >
                {@preference_error}
              </p>
              <div class="flex justify-end">
                <.button id="save-persona-preference" variant="primary">
                  Save routing signals
                </.button>
              </div>
            </.form>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp priority_options, do: [{"Low", "low"}, {"Normal", "normal"}, {"High", "high"}]
end
