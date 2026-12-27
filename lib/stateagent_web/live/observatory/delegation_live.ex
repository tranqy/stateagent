defmodule StateagentWeb.Observatory.DelegationLive do
  @moduledoc """
  Observatory's routing-policy surface.

  This page deliberately persists policy only through `Delegation.Preferences`.
  The candidate preview is a pure Router projection over the installed catalog;
  it does not probe providers or launch work.
  """
  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components
  import StateagentWeb.Observatory.PreferenceForm

  alias Stateagent.Diagnostics

  alias Stateagent.Delegation.{
    CapabilitySnapshot,
    Preference,
    Preferences,
    Router,
    TaskRequirements
  }

  alias Stateagent.Runner.Catalog

  @impl true
  def mount(_params, _session, socket) do
    preference = load_preference()
    snapshot = capability_snapshot()

    {:ok,
     socket
     |> assign(page_title: "Delegation routing")
     |> assign(:capability_snapshot, snapshot)
     |> assign(:profiles, snapshot.profiles)
     |> assign(:preference, preference)
     |> assign(:saved_preference, preference)
     |> assign(:form, to_form(form_params(preference), as: :delegation))
     |> assign_preview()}
  end

  @impl true
  def handle_event("preview", %{"delegation" => params}, socket) do
    preference = preference_from_params(params, socket.assigns.saved_preference)

    {:noreply,
     socket
     |> assign(:form, to_form(params, as: :delegation))
     |> assign(:preference, preference)
     |> assign_preview()}
  end

  def handle_event("save", %{"delegation" => params}, socket) do
    preference = preference_from_params(params, socket.assigns.saved_preference)

    case Preferences.put(preference) do
      {:ok, saved} ->
        {:noreply,
         socket
         |> assign(:preference, saved)
         |> assign(:saved_preference, saved)
         |> assign(:form, to_form(form_params(saved), as: :delegation))
         |> assign_preview()
         |> put_flash(
           :info,
           "Global delegation policy saved. It will constrain every future dispatch."
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, Diagnostics.format_error(reason, "Could not save policy"))}
    end
  end

  def handle_event("use_candidate", %{"harness" => harness}, socket) do
    params =
      socket.assigns.form.params
      |> Map.put("forced_harness", harness)
      |> Map.put("routing_mode", "ask_first")

    {:noreply,
     socket
     |> assign(:form, to_form(params, as: :delegation))
     |> assign(:preference, preference_from_params(params, socket.assigns.saved_preference))
     |> assign_preview()}
  end

  defp assign_preview(socket) do
    requirements = %TaskRequirements{}
    result = Router.select(socket.assigns.profiles, requirements, [socket.assigns.preference])
    assign(socket, :preview, result)
  end

  defp load_preference do
    case Preferences.get(:global) do
      {:ok, nil} -> blank_preference()
      {:ok, preference} -> preference
      {:error, _reason} -> blank_preference()
    end
  end

  defp blank_preference, do: %Preference{scope: :global, routing_mode: :automatic}

  defp capability_snapshot do
    loader = Application.get_env(:stateagent, :observatory_capability_loader, Catalog)

    case CapabilitySnapshot.resolve(capability_loader: loader) do
      {:ok, snapshot} ->
        snapshot

      {:error, _reason} ->
        %CapabilitySnapshot{profiles: [], models: %{}, fingerprint: "unavailable", evidence: %{}}
    end
  end

  defp form_params(preference) do
    %{
      "routing_mode" => to_string(preference.routing_mode || :automatic),
      "forced_harness" => shown_harness(preference.forced),
      "preferred_harness" => shown_harness(preference.preferred),
      "avoided_harness" => shown_harness(preference.avoided),
      "disallowed_harness" => shown_harness(preference.disallowed),
      "cost" => priority(preference.priorities, :cost),
      "speed" => priority(preference.priorities, :speed),
      "quality" => priority(preference.priorities, :quality)
    }
  end

  defp preference_from_params(params, saved) do
    disallowed = edit_choice(saved.disallowed, params["disallowed_harness"])
    forced = edit_choice(saved.forced, params["forced_harness"])

    {:ok, preference} =
      Preference.new(%{
        scope: :global,
        routing_mode: Map.get(params, "routing_mode", "automatic"),
        forced: Map.drop(forced, Map.keys(disallowed)),
        preferred: edit_choice(saved.preferred, params["preferred_harness"]),
        avoided: edit_choice(saved.avoided, params["avoided_harness"]),
        disallowed: disallowed,
        priorities: priorities(params)
      })

    preference
  end

  defp priorities(params) do
    Map.new([:cost, :speed, :quality], fn key ->
      {key, Map.get(params, Atom.to_string(key), "normal")}
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:delegation} />
      <header class="max-w-3xl space-y-2">
        <h1 class="text-2xl font-semibold tracking-tight">Delegation routing</h1>
        <p class="text-sm text-base-content/70">
          Set a durable global policy, inspect its effective candidates, then make any per-dispatch choice explicit. A disallowed harness is never an eligible candidate.
        </p>
      </header>
      <div class="grid max-w-5xl gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(20rem,.8fr)]">
        <.form
          for={@form}
          id="delegation-policy-form"
          phx-change="preview"
          phx-submit="save"
          class="rounded-2xl border border-base-300 bg-base-100 p-5 shadow-sm space-y-4"
        >
          <.input
            type="select"
            field={@form[:routing_mode]}
            label="Routing mode"
            options={[
              {"Automatic", "automatic"},
              {"Ask first", "ask_first"},
              {"Manual only", "manual_only"}
            ]}
          />
          <p id="delegation-policy-help" class="text-xs text-base-content/55">
            Ask first pauses for an operator choice; manual only never auto-selects. A narrower dispatch override can refine this policy but cannot re-allow exclusions.
          </p>
          <div class="grid gap-3 sm:grid-cols-2">
            <.input
              type="select"
              field={@form[:forced_harness]}
              label="Force harness"
              prompt="No forced harness"
              options={Catalog.options()}
            />
            <.input
              type="select"
              field={@form[:preferred_harness]}
              label="Prefer harness"
              prompt="No preference"
              options={Catalog.options()}
            />
            <.input
              type="select"
              field={@form[:avoided_harness]}
              label="Avoid harness"
              prompt="No avoidance"
              options={Catalog.options()}
            />
            <.input
              type="select"
              field={@form[:disallowed_harness]}
              label="Disallow harness"
              prompt="No exclusion"
              options={Catalog.options()}
            />
          </div>
          <.kept_choices id="delegation-kept-choices" preference={@saved_preference} />
          <fieldset id="delegation-priorities" class="grid gap-3 sm:grid-cols-3">
            <legend class="text-sm font-medium">Priorities</legend><.input
              type="select"
              field={@form[:cost]}
              label="Cost"
              options={priority_options()}
            /><.input type="select" field={@form[:speed]} label="Speed" options={priority_options()} /><.input
              type="select"
              field={@form[:quality]}
              label="Quality"
              options={priority_options()}
            />
          </fieldset>
          <div class="flex justify-end">
            <.button id="save-delegation-policy" variant="primary">Save policy</.button>
          </div>
        </.form>
        <section
          id="delegation-candidate-preview"
          class="rounded-2xl border border-base-300 bg-base-100 p-5 shadow-sm"
          aria-labelledby="delegation-preview-title"
        >
          <h2 id="delegation-preview-title" class="text-sm font-semibold">
            Effective candidate preview
          </h2>
          <p class="mt-1 text-xs text-base-content/55">
            A deterministic preview from one bounded capability refresh and the current policy. It does not start a child run.
          </p>
          <p
            id="delegation-capability-fingerprint"
            class="mt-2 break-all font-mono text-[0.65rem] text-base-content/45"
          >
            Snapshot {@capability_snapshot.fingerprint}
          </p>
          <%= case @preview do %>
            <% {:ok, result} -> %>
              <p id="delegation-preview-outcome" class="mt-3 badge badge-outline">{result.outcome}</p>
              <ul class="mt-3 space-y-2">
                <li
                  :for={candidate <- result.candidates}
                  id={"delegation-candidate-#{delegation_candidate_dom_id(candidate)}"}
                  class={[
                    "rounded-lg border p-3",
                    candidate.eligible? && "border-success/30 bg-success/5",
                    !candidate.eligible? && "border-base-300 bg-base-200/40 opacity-60"
                  ]}
                >
                  <div class="flex items-center gap-2">
                    <span class="font-medium">
                      {candidate.harness_id}{if(candidate.model_id, do: ":#{candidate.model_id}")}{if(
                        candidate.permission_mode_id,
                        do: " · #{candidate.permission_mode_id}"
                      )}
                    </span><span class="ms-auto text-xs">{if(
                      candidate.eligible?,
                      do: "eligible",
                      else: Enum.join(candidate.exclusion_reasons, ", ")
                    )}</span>
                  </div>
                  <button
                    :if={candidate.eligible?}
                    id={"choose-delegation-candidate-#{delegation_candidate_dom_id(candidate)}"}
                    type="button"
                    phx-click="use_candidate"
                    phx-value-harness={candidate.harness_id}
                    class="btn btn-ghost btn-xs mt-2"
                  >Use for next dispatch</button>
                </li>
              </ul>
            <% {:error, reason} -> %>
              <p id="delegation-preview-error" role="alert" class="mt-3 text-sm text-error">
                {Diagnostics.format_error(reason, "Preview unavailable")}
              </p>
          <% end %>
          <p class="mt-4 text-xs text-base-content/50">
            <.guide_hint anchor="delegation" label="routing and delegation" />
          </p>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp delegation_candidate_dom_id(candidate) do
    values = [candidate.harness_id, candidate.model_id || "", candidate.permission_mode_id || ""]

    digest =
      values
      |> Enum.join(<<0>>)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    candidate.harness_id <> "-" <> String.slice(digest, 0, 16)
  end

  defp priority_options, do: [{"Low", "low"}, {"Normal", "normal"}, {"High", "high"}]
end
