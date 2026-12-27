defmodule StateagentWeb.Observatory.Components do
  @moduledoc """
  Shared function components and formatting helpers for the Observatory.

  Session views are pure subscribers of the event spine: they render from
  the event log (plus live PubSub broadcasts), which is why a finished
  session's page is its replay. The Projects surface separately manages
  durable workspace definitions; it never writes session lifecycle events.
  """

  use StateagentWeb, :html

  @doc "The Observatory sub-navigation."
  attr :active, :atom,
    default: nil,
    values: [:sessions, :projects, :personas, :delegation, :firehose, :guide, nil]

  def observatory_nav(assigns) do
    ~H"""
    <nav id="observatory-nav" class="flex flex-wrap items-center gap-3 border-b border-base-300 pb-4">
      <.link navigate={~p"/observatory"} class="flex items-center gap-2">
        <.icon name="hero-signal" class="size-5 text-primary" />
        <span class="text-lg font-semibold tracking-tight">Observatory</span>
      </.link>
      <span class="hidden text-xs text-base-content/50 sm:inline">
        sessions replay from the event spine
      </span>
      <div class="ms-auto flex items-center gap-1">
        <.link
          id="nav-sessions"
          navigate={~p"/observatory"}
          class={["btn btn-sm", if(@active == :sessions, do: "btn-primary", else: "btn-ghost")]}
        >
          Sessions
        </.link>
        <.link
          id="nav-projects"
          navigate={~p"/observatory/projects"}
          class={["btn btn-sm", if(@active == :projects, do: "btn-primary", else: "btn-ghost")]}
        >
          Projects
        </.link>
        <.link
          id="nav-personas"
          navigate={~p"/observatory/personas"}
          class={["btn btn-sm", if(@active == :personas, do: "btn-primary", else: "btn-ghost")]}
        >
          Personas
        </.link>
        <.link
          id="nav-delegation"
          navigate={~p"/observatory/delegation"}
          class={["btn btn-sm", if(@active == :delegation, do: "btn-primary", else: "btn-ghost")]}
        >Routing</.link>
        <.link
          id="nav-firehose"
          navigate={~p"/observatory/firehose"}
          class={["btn btn-sm", if(@active == :firehose, do: "btn-primary", else: "btn-ghost")]}
        >
          Firehose
        </.link>
        <.link
          id="nav-guide"
          navigate={~p"/observatory/guide"}
          class={["btn btn-sm", if(@active == :guide, do: "btn-primary", else: "btn-ghost")]}
        >
          Guide
        </.link>
        <a :if={dev_routes?()} id="nav-dashboard" href="/dev/dashboard" class="btn btn-sm btn-ghost">
          LiveDashboard
        </a>
      </div>
    </nav>
    """
  end

  @doc """
  One-line contextual learning link into a guide section — the hook from a
  live artifact (tool card, permission card, raw payload) to the concept
  behind it. Deliberately quiet: one line, muted until hovered.
  """
  attr :anchor, :string, required: true, doc: "guide section id, e.g. \"permission-gate\""
  attr :label, :string, required: true

  def guide_hint(assigns) do
    ~H"""
    <.link
      navigate={~p"/observatory/guide" <> "#" <> @anchor}
      class="inline-flex items-center gap-1 text-xs text-base-content/40 transition-colors hover:text-primary"
    >
      <.icon name="hero-academic-cap" class="size-3" /> {@label}
    </.link>
    """
  end

  @doc "A bounded, server-rendered project file mention picker."
  attr :id, :string, required: true
  attr :results_id, :string, required: true
  attr :chooser_id, :string, required: true
  attr :mention, :map, required: true

  def file_mentions(assigns) do
    ~H"""
    <div
      :if={@mention.active?}
      id={@id}
      class="absolute inset-x-0 top-full z-30 mt-2 overflow-hidden rounded-xl border border-base-300 bg-base-100 shadow-xl"
      role="listbox"
      data-file-mention-mode={if(@mention.browse?, do: "browse", else: "search")}
      aria-label="Project files"
      aria-busy={to_string(@mention.status == :loading)}
    >
      <div class="border-b border-base-300 px-3 py-2 text-[11px] font-semibold uppercase tracking-wide text-base-content/50">
        {if(@mention.browse?, do: "Browse project files", else: "Project files")}
      </div>
      <div id={@results_id} class="max-h-64 overflow-y-auto p-1">
        <p
          :if={@mention.status == :loading}
          class="px-3 py-3 text-xs text-base-content/55"
          role="status"
        >
          Finding files…
        </p>
        <p
          :if={@mention.status == :error}
          class="px-3 py-3 text-xs text-error"
          role="alert"
        >
          Project files are unavailable right now.
        </p>
        <p
          :if={@mention.status == :ready and @mention.paths == []}
          class="px-3 py-3 text-xs text-base-content/55"
        >
          No matching project files.
        </p>
        <button
          :for={{path, index} <- Enum.with_index(@mention.paths)}
          id={"#{@results_id}-#{index}"}
          type="button"
          role="option"
          data-file-mention-result
          data-file-mention-path={path}
          class="flex w-full items-center gap-2 rounded-lg px-3 py-2 text-left font-mono text-xs transition hover:bg-primary/10 focus:bg-primary/10 focus:outline-none"
        >
          <.icon name="hero-document" class="size-4 shrink-0 text-base-content/40" />
          <span class="min-w-0 truncate">{path}</span>
        </button>
        <p
          :if={@mention.status == :ready and @mention.truncated?}
          class="px-3 py-2 text-[11px] text-warning"
        >
          Search stopped at the project safety limit. Refine the mention to narrow results.
        </p>
      </div>
      <button
        id={@chooser_id}
        type="button"
        data-file-mention-browse
        class="flex w-full items-center gap-2 border-t border-base-300 px-4 py-3 text-left text-xs font-semibold text-primary transition hover:bg-primary/5 focus:bg-primary/10 focus:outline-none"
      >
        <.icon name="hero-folder-open" class="size-4" /> Browse all project files
      </button>
    </div>
    """
  end

  @doc "Textarea boundary and colocated interaction contract for file mentions."
  attr :id, :string, required: true
  attr :composer, :string, required: true
  attr :authority, :string, default: nil
  attr :mention, :map, required: true
  attr :mentions_id, :string, required: true
  attr :results_id, :string, required: true
  attr :chooser_id, :string, required: true
  slot :inner_block, required: true

  def file_mention_composer(assigns) do
    ~H"""
    <div
      id={@id}
      class="relative"
      phx-hook=".FileMention"
      data-file-mention-composer={@composer}
      data-file-mention-authority={@authority}
    >
      {render_slot(@inner_block)}
      <.file_mentions
        id={@mentions_id}
        results_id={@results_id}
        chooser_id={@chooser_id}
        mention={@mention}
      />
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".FileMention">
      export default {
        mounted() {
          this.textarea = this.el.querySelector("textarea")
          this.generation = 0
          this.activeIndex = -1
          this.lastAuthority = this.el.dataset.fileMentionAuthority || ""
          this.suppressNextInput = false
          this.onInput = () => this.query()
          this.onKeydown = event => this.keydown(event)
          this.onCaret = () => this.validateToken()
          this.onClick = event => this.click(event)
          this.onPointerdown = event => {
            if (event.target.closest("[data-file-mention-result], [data-file-mention-browse]")) {
              event.preventDefault()
            }
          }

          this.textarea?.addEventListener("input", this.onInput)
          this.textarea?.addEventListener("keydown", this.onKeydown)
          this.textarea?.addEventListener("click", this.onCaret)
          this.textarea?.addEventListener("keyup", this.onCaret)
          this.el.addEventListener("click", this.onClick)
          this.el.addEventListener("pointerdown", this.onPointerdown)
        },

        updated() {
          const authority = this.el.dataset.fileMentionAuthority || ""
          if (authority !== this.lastAuthority) {
            this.lastAuthority = authority
            this.activeIndex = -1
            this.pushEvent("file_mention_dismiss", {composer: this.composer()})
          }
          this.syncSelection()
        },

        destroyed() {
          this.textarea?.removeEventListener("input", this.onInput)
          this.textarea?.removeEventListener("keydown", this.onKeydown)
          this.textarea?.removeEventListener("click", this.onCaret)
          this.textarea?.removeEventListener("keyup", this.onCaret)
          this.el.removeEventListener("click", this.onClick)
          this.el.removeEventListener("pointerdown", this.onPointerdown)
        },

        composer() {
          return this.el.dataset.fileMentionComposer
        },

        activeToken() {
          if (!this.textarea || !this.lastAuthority) return null
          const caret = this.textarea.selectionStart
          if (caret == null) return null
          const before = this.textarea.value.slice(0, caret)
          const match = before.match(/(^|\s)@([^\s]*)$/)
          if (!match) return null
          return {start: caret - match[2].length - 1, end: caret, query: match[2]}
        },

        query() {
          if (this.suppressNextInput) {
            this.suppressNextInput = false
            return
          }

          const token = this.activeToken()
          if (!token) {
            this.activeIndex = -1
            this.pushEvent("file_mention_dismiss", {composer: this.composer()})
            return
          }

          this.token = token
          this.activeIndex = -1
          this.generation += 1
          this.pushEvent("file_mention_query", {
            composer: this.composer(),
            authority: this.lastAuthority,
            query: token.query,
            generation: this.generation
          })
        },

        validateToken() {
          if (!this.el.querySelector("[role=listbox]")) return
          const token = this.activeToken()
          if (token) {
            this.token = token
          } else {
            this.activeIndex = -1
            this.pushEvent("file_mention_dismiss", {composer: this.composer()})
          }
        },

        keydown(event) {
          const options = this.options()
          const open = !!this.el.querySelector("[role=listbox]")
          if (!open) return

          if (event.key === "Escape") {
            event.preventDefault()
            this.activeIndex = -1
            this.pushEvent("file_mention_dismiss", {composer: this.composer()})
          } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            if (options.length === 0) return
            event.preventDefault()
            const delta = event.key === "ArrowDown" ? 1 : -1
            this.activeIndex = (this.activeIndex + delta + options.length) % options.length
            this.syncSelection()
          } else if ((event.key === "Enter" || event.key === "Tab") && options.length > 0) {
            event.preventDefault()
            const index = this.activeIndex < 0 ? 0 : this.activeIndex
            this.insert(options[index].dataset.fileMentionPath)
          }
        },

        click(event) {
          const option = event.target.closest("[data-file-mention-result]")
          if (option) {
            event.preventDefault()
            this.insert(option.dataset.fileMentionPath)
            return
          }

          if (event.target.closest("[data-file-mention-browse]")) {
            event.preventDefault()
            this.generation += 1
            this.pushEvent("file_mention_browse", {
              composer: this.composer(),
              authority: this.lastAuthority,
              query: this.token?.query || "",
              generation: this.generation
            })
          }
        },

        insert(path) {
          const token = this.activeToken()
          if (!token || !path) return
          const reference = `@file(${JSON.stringify(path)})`
          const value = this.textarea.value
          this.textarea.value = value.slice(0, token.start) + reference + value.slice(token.end)
          const caret = token.start + reference.length
          this.textarea.setSelectionRange(caret, caret)
          this.textarea.focus()
          this.suppressNextInput = true
          this.textarea.dispatchEvent(new Event("input", {bubbles: true}))
          this.pushEvent("file_mention_dismiss", {composer: this.composer()})
        },

        options() {
          return Array.from(this.el.querySelectorAll("[data-file-mention-result]"))
        },

        syncSelection() {
          const options = this.options()
          if (this.activeIndex >= options.length) this.activeIndex = options.length - 1
          options.forEach((option, index) => {
            const selected = index === this.activeIndex
            option.setAttribute("aria-selected", selected ? "true" : "false")
            if (selected) option.scrollIntoView({block: "nearest"})
          })
        }
      }
    </script>
    """
  end

  @doc "Runner-scoped model chooser for session setup."
  attr :form, :any, required: true
  attr :picker, :map, required: true

  def model_chooser(assigns) do
    ~H"""
    <section
      id="model-chooser"
      class="overflow-hidden rounded-2xl border border-base-300 bg-gradient-to-br from-base-100 via-base-100 to-primary/5 shadow-sm"
      aria-labelledby="model-chooser-title"
      aria-busy={to_string(@picker.status == :loading)}
    >
      <div class="flex flex-col gap-3 border-b border-base-300/80 px-4 py-4 sm:flex-row sm:items-start sm:justify-between">
        <div class="flex gap-3">
          <div class="flex size-9 shrink-0 items-center justify-center rounded-xl bg-primary/10 text-primary">
            <.icon name="hero-cpu-chip" class="size-5" />
          </div>
          <div>
            <h2 id="model-chooser-title" class="text-sm font-semibold">Model</h2>
            <p class="mt-0.5 text-xs leading-relaxed text-base-content/55">
              Choices are scoped to
              <span id="model-runner-label" class="font-medium text-base-content/75">{@picker.runner_label}</span>
              <span :if={@picker.provider_label}> · {@picker.provider_label}</span>
            </p>
          </div>
        </div>

        <button
          id="refresh-model-capabilities"
          type="button"
          phx-click="refresh_model_capabilities"
          disabled={@picker.status == :loading}
          class="inline-flex min-h-9 items-center justify-center gap-1.5 self-start rounded-lg border border-base-300 bg-base-100 px-3 text-xs font-medium text-base-content/70 shadow-sm transition hover:border-primary/40 hover:text-primary focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary disabled:cursor-wait disabled:opacity-50"
        >
          <.icon
            name="hero-arrow-path"
            class={["size-3.5", @picker.status == :loading && "motion-safe:animate-spin"]}
          />
          {if(@picker.status == :loading, do: "Checking…", else: "Refresh")}
        </button>
      </div>

      <div class="space-y-4 px-4 py-4">
        <div
          :if={@picker.status == :loading}
          id="model-capabilities-loading"
          class="flex items-center gap-3 rounded-xl border border-info/25 bg-info/5 px-3 py-3 text-sm text-base-content/65"
          role="status"
        >
          <span class="size-2 shrink-0 rounded-full bg-info motion-safe:animate-pulse" />
          Checking models supported by this runner…
        </div>

        <div
          :if={@picker.status == :error}
          id="model-capabilities-error"
          class="flex gap-3 rounded-xl border border-error/30 bg-error/5 px-3 py-3"
          role="alert"
        >
          <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0 text-error" />
          <div>
            <p class="text-sm font-medium text-error">Model catalog could not be loaded</p>
            <p class="mt-1 text-xs text-base-content/60">{@picker.message}</p>
          </div>
        </div>

        <%= if @picker.status == :ready do %>
          <.input
            type="select"
            id="new-session-model"
            field={@form[:model_id]}
            label="Session model override"
            prompt={@picker.prompt}
            options={@picker.options}
            disabled={@picker.availability != :available or @picker.options == []}
            aria-describedby="model-selection-help model-capability-source"
          />

          <div
            :if={@picker.effective}
            id="model-effective-selection"
            class="grid gap-3 rounded-xl border border-primary/20 bg-primary/5 p-3 sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center"
            aria-live="polite"
          >
            <div class="min-w-0">
              <p class="text-[10px] font-semibold uppercase tracking-[0.14em] text-base-content/45">
                Effective model at launch
              </p>
              <p id="model-effective-label" class="mt-1 truncate text-sm font-semibold">
                {@picker.effective.label}
              </p>
              <p
                id="model-effective-id"
                class="mt-0.5 break-all font-mono text-[11px] text-base-content/55"
              >
                {@picker.effective.id}
              </p>
              <div
                :if={@picker.effective.kind_label}
                id="model-effective-kind"
                class="mt-2 flex flex-wrap items-center gap-2 text-[11px]"
              >
                <span class="rounded-full border border-primary/20 bg-base-100 px-2 py-0.5 font-semibold text-primary">
                  {@picker.effective.kind_label}
                </span>
                <span :if={@picker.effective.stability_note} class="text-base-content/50">
                  {@picker.effective.stability_note}
                </span>
              </div>
            </div>
            <span
              id="model-selection-source"
              class="inline-flex w-fit items-center rounded-full border border-primary/25 bg-base-100 px-2.5 py-1 text-[11px] font-semibold text-primary"
            >
              {@picker.effective.source_label}
            </span>
          </div>

          <div
            :if={@picker.message}
            id="model-capability-notice"
            class={[
              "flex gap-2 rounded-xl border px-3 py-2.5 text-xs leading-relaxed",
              @picker.availability == :available &&
                "border-warning/30 bg-warning/5 text-base-content/70",
              @picker.availability != :available && "border-error/30 bg-error/5 text-base-content/70"
            ]}
            role={if(@picker.availability == :available, do: "status", else: "alert")}
          >
            <.icon
              name={
                if(@picker.availability == :available,
                  do: "hero-information-circle",
                  else: "hero-exclamation-triangle"
                )
              }
              class="mt-0.5 size-4 shrink-0"
            />
            <span>{@picker.message}</span>
          </div>

          <div
            :if={@picker.display_only_models != []}
            id="model-display-only"
            class="rounded-xl border border-base-300 bg-base-200/35 p-3"
          >
            <p class="text-[10px] font-semibold uppercase tracking-[0.14em] text-base-content/45">
              Known but not launchable
            </p>
            <ul class="mt-2 flex flex-wrap gap-2">
              <li :for={model <- @picker.display_only_models} id={"model-unavailable-#{model.dom_id}"}>
                <span class="inline-flex items-center gap-1.5 rounded-full border border-base-300 bg-base-100 px-2.5 py-1 text-xs text-base-content/65">
                  {model.label}
                  <span class="font-mono text-[10px] text-base-content/40">{model.availability}</span>
                </span>
              </li>
            </ul>
          </div>

          <div
            id="model-capability-source"
            class="flex flex-wrap items-center gap-x-2 gap-y-1 text-[11px] text-base-content/45"
          >
            <span class={[
              "rounded-full px-2 py-0.5 font-semibold uppercase tracking-wide",
              @picker.source.fallback? && "bg-warning/15 text-warning",
              !@picker.source.fallback? && "bg-base-200 text-base-content/55"
            ]}>
              {if(@picker.source.fallback?, do: "fallback catalog", else: @picker.source.kind_label)}
            </span>
            <span :if={@picker.source.version} class="font-mono">{@picker.source.version}</span>
            <span :if={@picker.source.observed_at}>observed {@picker.source.observed_at}</span>
          </div>
        <% end %>

        <p id="model-selection-help" class="text-xs leading-relaxed text-base-content/50">
          Leave the override blank to use the first configured default. Stateagent validates the
          public model ID again before launch; provider-specific values never enter this form.
          <.guide_hint anchor="model-selection" label="how selection works" />
        </p>
      </div>
    </section>
    """
  end

  @doc "Runner-scoped permission-mode chooser for session setup."
  attr :form, :any, required: true
  attr :picker, :map, required: true

  def permission_chooser(assigns) do
    ~H"""
    <section
      id="permission-chooser"
      class="overflow-hidden rounded-2xl border border-base-300 bg-gradient-to-br from-base-100 via-base-100 to-warning/5 shadow-sm"
      aria-labelledby="permission-chooser-title"
      aria-busy={to_string(@picker.status == :loading)}
    >
      <div class="flex flex-col gap-3 border-b border-base-300/80 px-4 py-4 sm:flex-row sm:items-start sm:justify-between">
        <div class="flex gap-3">
          <div class="flex size-9 shrink-0 items-center justify-center rounded-xl bg-warning/10 text-warning">
            <.icon name="hero-shield-check" class="size-5" />
          </div>
          <div>
            <h2 id="permission-chooser-title" class="text-sm font-semibold">Permissions</h2>
            <p class="mt-0.5 text-xs leading-relaxed text-base-content/55">
              Modes are specific to
              <span id="permission-runner-label" class="font-medium text-base-content/75">{@picker.runner_label}</span>
              <span :if={@picker.provider_label}> · {@picker.provider_label}</span>
            </p>
          </div>
        </div>

        <button
          id="refresh-permission-capabilities"
          type="button"
          phx-click="refresh_model_capabilities"
          disabled={@picker.status == :loading}
          class="inline-flex min-h-9 items-center justify-center gap-1.5 self-start rounded-lg border border-base-300 bg-base-100 px-3 text-xs font-medium text-base-content/70 shadow-sm transition hover:border-warning/50 hover:text-warning focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-warning disabled:cursor-wait disabled:opacity-50"
        >
          <.icon
            name="hero-arrow-path"
            class={["size-3.5", @picker.status == :loading && "motion-safe:animate-spin"]}
          />
          {if(@picker.status == :loading, do: "Checking…", else: "Refresh")}
        </button>
      </div>

      <div class="space-y-4 px-4 py-4">
        <div
          :if={@picker.status == :loading}
          id="permission-capabilities-loading"
          class="flex items-center gap-3 rounded-xl border border-info/25 bg-info/5 px-3 py-3 text-sm text-base-content/65"
          role="status"
        >
          <span class="size-2 shrink-0 rounded-full bg-info motion-safe:animate-pulse" />
          Checking permission modes supported by this runner…
        </div>

        <div
          :if={@picker.status == :error}
          id="permission-capabilities-error"
          class="flex gap-3 rounded-xl border border-error/30 bg-error/5 px-3 py-3"
          role="alert"
        >
          <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0 text-error" />
          <div>
            <p class="text-sm font-medium text-error">Permission catalog could not be loaded</p>
            <p class="mt-1 text-xs text-base-content/60">{@picker.message}</p>
          </div>
        </div>

        <%= if @picker.status == :ready do %>
          <.input
            type="select"
            id="new-session-permission-mode"
            field={@form[:permission_mode_id]}
            label="Session permission override"
            prompt={@picker.prompt}
            options={@picker.options}
            disabled={@picker.availability != :available or @picker.options == []}
            aria-describedby="permission-selection-help permission-capability-source"
          />

          <div
            :if={@picker.effective}
            id="permission-effective-selection"
            class="space-y-3 rounded-xl border border-warning/25 bg-warning/5 p-3"
            aria-live="polite"
          >
            <div class="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
              <div class="min-w-0">
                <p class="text-[10px] font-semibold uppercase tracking-[0.14em] text-base-content/45">
                  Effective permissions at launch
                </p>
                <p id="permission-effective-label" class="mt-1 text-sm font-semibold">
                  {@picker.effective.label}
                </p>
                <p
                  id="permission-effective-id"
                  class="mt-0.5 break-all font-mono text-[11px] text-base-content/55"
                >
                  {@picker.effective.id}
                </p>
              </div>
              <span
                id="permission-selection-source"
                class="inline-flex w-fit shrink-0 items-center rounded-full border border-warning/30 bg-base-100 px-2.5 py-1 text-[11px] font-semibold text-warning"
              >
                {@picker.effective.source_label}
              </span>
            </div>

            <p
              id="permission-effective-description"
              class="text-xs leading-relaxed text-base-content/70"
            >
              {@picker.effective.description}
            </p>

            <dl id="permission-consequences" class="grid gap-2 sm:grid-cols-3">
              <div class="min-w-0 rounded-lg border border-base-300/80 bg-base-100 px-2.5 py-2">
                <dt class="text-[10px] font-semibold uppercase tracking-wide text-base-content/45">
                  Filesystem
                </dt>
                <dd
                  id="permission-filesystem"
                  class="mt-1 text-xs leading-relaxed text-base-content/75"
                >
                  {@picker.effective.filesystem_label}
                </dd>
              </div>
              <div class="min-w-0 rounded-lg border border-base-300/80 bg-base-100 px-2.5 py-2">
                <dt class="text-[10px] font-semibold uppercase tracking-wide text-base-content/45">
                  Commands
                </dt>
                <dd id="permission-commands" class="mt-1 text-xs leading-relaxed text-base-content/75">
                  {@picker.effective.commands_label}
                </dd>
              </div>
              <div class="min-w-0 rounded-lg border border-base-300/80 bg-base-100 px-2.5 py-2">
                <dt class="text-[10px] font-semibold uppercase tracking-wide text-base-content/45">
                  Network
                </dt>
                <dd id="permission-network" class="mt-1 text-xs leading-relaxed text-base-content/75">
                  {@picker.effective.network_label}
                </dd>
              </div>
            </dl>
          </div>

          <div
            :if={@picker.confirmation_required?}
            id="permission-confirmation-panel"
            class="rounded-xl border border-warning/40 bg-warning/10 px-3 py-3"
            role="group"
            aria-labelledby="permission-confirmation-title"
          >
            <p id="permission-confirmation-title" class="text-sm font-semibold text-base-content">
              Confirm broader access
            </p>
            <p
              id="permission-confirmation-help"
              class="mt-1 text-xs leading-relaxed text-base-content/65"
            >
              This mode's capability metadata allows broader filesystem, command, or network access.
              Confirm this exact runner and mode before launch.
            </p>
            <div class="mt-2">
              <.input
                type="checkbox"
                id="permission-mode-confirmation"
                field={@form[:permission_mode_confirmation]}
                label="Use this broader permission mode"
                aria-describedby="permission-confirmation-help"
              />
            </div>
          </div>

          <div
            :if={@picker.message}
            id="permission-capability-notice"
            class={[
              "flex gap-2 rounded-xl border px-3 py-2.5 text-xs leading-relaxed",
              @picker.availability == :available &&
                "border-warning/30 bg-warning/5 text-base-content/70",
              @picker.availability != :available && "border-error/30 bg-error/5 text-base-content/70"
            ]}
            role={if(@picker.availability == :available, do: "status", else: "alert")}
          >
            <.icon name="hero-information-circle" class="mt-0.5 size-4 shrink-0" />
            <span>{@picker.message}</span>
          </div>

          <div
            :if={@picker.display_only_modes != []}
            id="permission-display-only"
            class="rounded-xl border border-base-300 bg-base-200/35 p-3"
          >
            <p class="text-[10px] font-semibold uppercase tracking-[0.14em] text-base-content/45">
              Known but not launchable
            </p>
            <ul class="mt-2 flex flex-wrap gap-2">
              <li
                :for={mode <- @picker.display_only_modes}
                id={"permission-unavailable-#{mode.dom_id}"}
              >
                <span class="inline-flex items-center gap-1.5 rounded-full border border-base-300 bg-base-100 px-2.5 py-1 text-xs text-base-content/65">
                  {mode.label}
                  <span class="font-mono text-[10px] text-base-content/40">{mode.availability}</span>
                </span>
              </li>
            </ul>
          </div>

          <div
            id="permission-capability-source"
            class="flex flex-wrap items-center gap-x-2 gap-y-1 text-[11px] text-base-content/45"
          >
            <span class="rounded-full bg-base-200 px-2 py-0.5 font-semibold uppercase tracking-wide">
              {@picker.source.kind_label}
            </span>
            <span :if={@picker.source.version} class="font-mono">{@picker.source.version}</span>
            <span :if={@picker.source.observed_at}>observed {@picker.source.observed_at}</span>
          </div>
        <% end %>

        <p id="permission-selection-help" class="text-xs leading-relaxed text-base-content/50">
          These descriptions summarize neutral capability metadata. Each runner enforces its own
          policy, so similarly named modes are not assumed equivalent. Blank uses the first
          configured default, and Stateagent validates the public mode ID again before launch.
          <.guide_hint anchor="permission-selection" label="how permission selection works" />
        </p>
      </div>
    </section>
    """
  end

  @doc "Badge-style deep link into the source viewer, optionally to a line."
  attr :file, :string,
    required: true,
    doc: "root-relative path, e.g. \"lib/stateagent/events.ex\""

  attr :line, :integer, default: nil
  attr :label, :string, default: nil

  def source_link(assigns) do
    ~H"""
    <.link
      navigate={source_path(@file, @line)}
      class="badge badge-outline badge-sm gap-1 font-mono transition-colors hover:badge-primary"
    >
      <.icon name="hero-code-bracket" class="size-3" />
      {@label || Path.basename(@file)}{if @line, do: ":#{@line}"}
    </.link>
    """
  end

  @doc "The source-viewer path for a root-relative file, with optional `#L<n>` anchor."
  def source_path(file, line \\ nil) do
    base = ~p"/observatory/source/#{Path.split(file)}"
    if line, do: base <> "#L#{line}", else: base
  end

  @doc "Color-coded badge for an event type, keyed by type family."
  attr :type, :string, required: true

  def type_badge(assigns) do
    ~H"""
    <span class={["badge badge-sm shrink-0 font-mono", type_badge_class(@type)]}>{@type}</span>
    """
  end

  @doc "A consistent identity badge for an actor recorded in event provenance."
  attr :actor, :map, default: nil
  attr :id, :string, default: nil

  def actor_badge(assigns) do
    actor = assigns.actor || %{"type" => "unknown", "id" => "legacy"}
    assigns = assign(assigns, actor: actor, label: actor_label(actor))

    ~H"""
    <span
      id={@id}
      class={["badge badge-sm gap-1 whitespace-nowrap", actor_badge_class(@actor["type"])]}
      title={"Recorded actor: #{@actor["type"]}:#{@actor["id"]}"}
    >
      <.icon name={actor_icon(@actor["type"])} class="size-3" /> {@label}
    </span>
    """
  end

  @doc "A compact badge describing the kind of work represented by a step."
  attr :label, :string, required: true
  attr :id, :string, default: nil

  def work_badge(assigns) do
    ~H"""
    <span id={@id} class="badge badge-ghost badge-sm whitespace-nowrap">{@label}</span>
    """
  end

  @doc "Human label for a persisted actor identity, including legacy events."
  def actor_label(%{"type" => "user"}), do: "User"
  def actor_label(%{"type" => "agent", "id" => id}), do: runner_label(id)
  def actor_label(%{"type" => "runner", "id" => id}), do: runner_label(id)
  def actor_label(%{"type" => "harness"}), do: "State Agent Harness"
  def actor_label(%{"type" => "operator"}), do: "Operator"
  def actor_label(%{"type" => "tool", "id" => id}), do: "Tool · #{id}"
  def actor_label(%{"type" => "os"}), do: "OS process"
  def actor_label(_actor), do: "Unknown actor (legacy)"

  @doc "Presentation label for a normalized runner id."
  def runner_label(id) do
    case String.downcase(to_string(id)) do
      "native" -> "Native Agent"
      "native_agent" -> "Native Agent"
      "claude" -> "Claude Agent"
      "codex" -> "Codex Agent"
      "opencode" -> "OpenCode Agent"
      other -> other |> String.replace("_", " ") |> String.capitalize() |> Kernel.<>(" Agent")
    end
  end

  @doc "Returns the runner actor recorded on a session's events."
  def active_runner(events) do
    Enum.find_value(events, fn event ->
      provenance = Stateagent.Events.Event.normalized_provenance(event)

      cond do
        is_map(provenance["runner"]) -> provenance["runner"]
        get_in(provenance, ["actor", "type"]) in ["runner", "agent"] -> provenance["actor"]
        true -> nil
      end
    end) || %{"type" => "unknown", "id" => "legacy"}
  end

  @doc "Actor to present for an event; agent decisions use their recorded runner identity."
  def provenance_actor(provenance) do
    case {provenance["actor"], provenance["runner"]} do
      {%{"type" => "agent"}, %{} = runner} -> runner
      {%{} = actor, _runner} -> actor
      _other -> %{"type" => "unknown", "id" => "legacy"}
    end
  end

  defp actor_badge_class("user"), do: "badge-primary badge-outline"
  defp actor_badge_class(type) when type in ["agent", "runner"], do: "badge-info"
  defp actor_badge_class("harness"), do: "badge-secondary badge-outline"
  defp actor_badge_class("operator"), do: "badge-warning"
  defp actor_badge_class(type) when type in ["tool", "os"], do: "badge-success badge-outline"
  defp actor_badge_class(_type), do: "badge-ghost"

  defp actor_icon("user"), do: "hero-user"
  defp actor_icon(type) when type in ["agent", "runner"], do: "hero-sparkles"
  defp actor_icon("harness"), do: "hero-cpu-chip"
  defp actor_icon("operator"), do: "hero-shield-check"
  defp actor_icon(type) when type in ["tool", "os"], do: "hero-wrench-screwdriver"
  defp actor_icon(_type), do: "hero-question-mark-circle"

  @doc """
  Badge for a derived session state (running / paused / idle / ended / error), plus
  `:stale` — the Observatory's rendering of "the log says idle but no
  process is alive to take a message" (state is derived from events,
  liveness from the Registry; they can disagree and the UI must not lie).
  """
  attr :state, :atom, required: true

  def state_badge(assigns) do
    ~H"""
    <span class={["badge badge-sm gap-1.5", state_badge_class(@state)]}>
      <span
        :if={@state == :running}
        class="size-1.5 rounded-full bg-current motion-safe:animate-pulse"
      />
      {@state}
    </span>
    """
  end

  defp type_badge_class("session." <> _), do: "badge-primary"
  defp type_badge_class("turn." <> _), do: "badge-secondary badge-outline"
  defp type_badge_class("message." <> _), do: "badge-primary badge-outline"
  defp type_badge_class("llm." <> _), do: "badge-info"
  defp type_badge_class("tool." <> _), do: "badge-success"
  defp type_badge_class("permission." <> _), do: "badge-warning"
  defp type_badge_class("browser.artifact." <> _), do: "badge-success badge-outline"
  defp type_badge_class("browser." <> _), do: "badge-secondary"
  defp type_badge_class("error"), do: "badge-error"
  defp type_badge_class(_type), do: "badge-ghost"

  defp state_badge_class(:running), do: "badge-info"
  defp state_badge_class(:paused), do: "badge-warning badge-outline"
  defp state_badge_class(:idle), do: "badge-accent badge-outline"
  defp state_badge_class(:stale), do: "badge-ghost"
  defp state_badge_class(:ended), do: "badge-success"
  defp state_badge_class(:error), do: "badge-error"

  @doc """
  The state to *render* for a session: the event-derived state corrected
  by Registry liveness. A log-idle session with no live process shows as
  `:stale` — it cannot actually accept a message, so rendering it
  invitingly "idle" would lie.
  """
  def display_state(:idle, false = _alive?), do: :stale
  def display_state(:paused, false = _alive?), do: :stale
  def display_state(state, _alive?), do: state

  @doc "Whether the dev-only routes (LiveDashboard) are mounted."
  def dev_routes?, do: !!Application.get_env(:stateagent, :dev_routes)

  @doc "Time of day with millisecond precision, e.g. `13:14:03.123`."
  def format_time(nil), do: ""

  def format_time(%DateTime{microsecond: {us, _precision}} = at) do
    millis = us |> div(1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    Calendar.strftime(at, "%H:%M:%S.") <> millis
  end

  @doc "Compact date + time, e.g. `08-24 13:14:03`."
  def format_datetime(nil), do: ""
  def format_datetime(%DateTime{} = at), do: Calendar.strftime(at, "%m-%d %H:%M:%S")

  @doc "Human duration from milliseconds."
  def format_duration(nil), do: "—"
  def format_duration(ms) when ms < 1_000, do: "#{ms}ms"
  def format_duration(ms) when ms < 60_000, do: "#{Float.round(ms / 1_000, 1)}s"
  def format_duration(ms), do: "#{div(ms, 60_000)}m #{ms |> rem(60_000) |> div(1_000)}s"

  @doc "Tool-call latency in milliseconds (`nil` while the call is running)."
  def format_latency(nil), do: "…"
  def format_latency(ms), do: "#{Float.round(ms * 1.0, 1)}ms"

  @doc "Pretty-printed JSON for a payload, falling back to `inspect/2`."
  def payload_json(term) do
    case Jason.encode(term, pretty: true) do
      {:ok, json} -> json
      {:error, _reason} -> inspect(term, pretty: true, limit: :infinity)
    end
  end

  @doc "One-line payload summary for feed rows (console-logger style)."
  def payload_summary(payload) when payload == %{}, do: ""

  def payload_summary(payload) do
    payload
    |> inspect(limit: 8, printable_limit: 100)
    |> String.slice(0, 140)
  end
end
