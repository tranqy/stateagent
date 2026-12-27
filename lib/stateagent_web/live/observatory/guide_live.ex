defmodule StateagentWeb.Observatory.GuideLive do
  @moduledoc """
  "How it works": the Observatory's learning surface.
  Short prose per concept — the loop, tools, the session harness, the
  permission gate, the event spine, streaming tokens, the system prompt,
  and the upcoming runner seam — each linking into the read-only source
  viewer
  (`StateagentWeb.Observatory.SourceLive`), because in this project the
  code *is* the curriculum. Existing views (transcript cards, permission
  cards, raw payloads) carry one-line `guide_hint` links back to the
  sections here.
  """

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components

  # The lines the guide links to, found by their text when this module is
  # compiled. Editing one of these files recompiles the guide, so a link can't
  # drift; compilation fails if the text is gone or no longer unique.
  @root Path.expand("../../../..", __DIR__)
  @anchors %{
    run: {"lib/stateagent/agent/loop.ex", "  def run(prompt, opts"},
    loop:
      {"lib/stateagent/agent/loop.ex",
       "  defp loop(session_id, messages, config, turn, round, usage, cause_id, recorded) do"},
    authorize: {"lib/stateagent/agent/loop.ex", "  defp authorize("},
    token: {"lib/stateagent/agent/loop.ex", ~s("llm.token",)},
    system: {"lib/stateagent/agent/loop.ex", "    * `:system` — "},
    await_permission:
      {"lib/stateagent/agent/session.ex", "  def handle_call({:await_permission, "},
    emit: {"lib/stateagent/events.ex", "  def emit(session_id, type, "},
    stream:
      {"lib/stateagent/llm/chat_completions.ex",
       "  def stream_chat_completion(body, on_delta \\\\"}
  }

  for file <- @anchors |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
    @external_resource Path.join(@root, file)
  end

  @lines Map.new(@anchors, fn {name, {file, text}} ->
           numbers =
             @root
             |> Path.join(file)
             |> File.read!()
             |> String.split("\n")
             |> Enum.with_index(1)
             |> Enum.filter(fn {line, _number} -> String.contains?(line, text) end)

           case numbers do
             [{_line, number}] ->
               {name, number}

             found ->
               raise "guide link #{inspect(name)}: #{length(found)} lines of #{file} contain #{inspect(text)}"
           end
         end)

  @doc false
  def anchors, do: @anchors

  defp line(name), do: Map.fetch!(@lines, name)

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :page_title, "How it works")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:guide} />

      <header class="space-y-2">
        <h1 class="text-2xl font-semibold tracking-tight">How this agent harness works</h1>
        <p class="max-w-3xl text-sm text-base-content/70">
          stateagent is deliberately small so you can read all of it. Each section below is a
          couple of paragraphs on one moving part, with links into a read-only viewer over this
          running app's own <code class="font-mono">lib/</code> tree — everything you watch in
          the Observatory is implemented in the files linked here.
        </p>
      </header>

      <div class="max-w-3xl space-y-10">
        <section id="loop" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">The agent loop: mechanism, not policy</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            An agent is a while-loop around an LLM call. <code class="font-mono">Loop.run/2</code>
            sends the conversation so far plus the tool
            schemas; the model answers either with text (the turn is over) or with
            <code class="font-mono">tool_calls</code>
            — in which case the loop executes them,
            appends the results as messages, and calls the model again (one more "round"). A
            <code class="font-mono">max_turns</code>
            guard caps a single turn at 25 rounds by default, stopping runaway loops. Reaching
            that boundary pauses rather than discards the turn: the operator can extend it by
            10 or 25 rounds and the model resumes from the retained post-tool-call state.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Notice what is <em>not</em> in the loop: no goals, no planning, no opinions about
            what the agent should do. The loop is pure mechanism — it moves messages and events.
            All policy lives in data it is handed: the system prompt, the tool descriptions, the
            user's prompt. That separation is what makes the loop this short.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/agent/loop.ex" line={line(:run)} label="loop.ex run/2" />
            <.source_link
              file="lib/stateagent/agent/loop.ex"
              line={line(:loop)}
              label="the loop itself"
            />
          </div>
        </section>

        <section id="tools" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Tools and the Tool behaviour</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            A tool is a module implementing <code class="font-mono">Stateagent.Tool</code>: a wire
            name, a description, JSON-Schema parameters — which together are <em>all the model
            ever sees</em>
            of the tool — plus a permission policy
            (<code class="font-mono">requires_approval?/0</code>) and a
            <code class="font-mono">run/2</code>
            that always returns text, even for failures. The
            registry in <code class="font-mono">tools.ex</code> is the only place tools are
            listed; the loop discovers them there and never hardcodes a name.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Read <code class="font-mono">bash.ex</code>
            as the interesting case: it declares
            <code class="font-mono">requires_approval?: true</code> (policy as data on the tool),
            times its command out, and returns the exit code inside the text result — the model
            has no channel besides text. It also spawns the command under a Port so it knows the
            shell's OS pid: on timeout — and on session cancel, through the cancel handle it
            registers — the whole process tree gets signaled, not just the BEAM task.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/tool.ex" label="tool.ex (behaviour)" />
            <.source_link file="lib/stateagent/tools.ex" label="tools.ex (registry)" />
            <.source_link file="lib/stateagent/tools/bash.ex" label="bash.ex" />
          </div>
        </section>

        <section id="session" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">The session harness: turns and idling</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            The loop is a plain synchronous function that executes one <em>turn</em>
            — a user
            message through to the model's final text, possibly over several LLM round-trips
            ("rounds"). Everything conversational is wrapped around it:
            <code class="font-mono">Stateagent.Agent.Session</code>
            is a GenServer (one per
            agent, under a <code class="font-mono">DynamicSupervisor</code>, addressed by session
            id via a <code class="font-mono">Registry</code>) that owns the <em>message history
            across turns</em>. It runs each turn in a monitored task so it never blocks, and when
            the turn completes it keeps the returned messages and goes <em>idle</em>
            — <code class="font-mono">send_message/2</code>
            appends the next user message (a <code class="font-mono">message.user</code>
            event) and starts the next turn over the
            full history. Every turn is bracketed by <code class="font-mono">turn.started</code>
            / <code class="font-mono">turn.completed</code> events, including the first.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Staying responsive is what enables the operator commands: resolving a pending
            permission check, <code class="font-mono">cancel/1</code>
            mid-turn, and <code class="font-mono">close/1</code>
            while idle. A session ends
            (<code class="font-mono">session.ended</code>) only by decision — close, cancel, or
            the idle timeout — never just because a turn finished; unrecoverable errors instead
            leave a trailing <code class="font-mono">error</code>
            as the terminal marker. And
            because sessions are <code class="font-mono">:temporary</code>
            and the log is the
            record, a dead session can be <em>resumed</em>: the verbatim
            <code class="font-mono">llm.request</code> raws rebuild the exact message list and a
            new process starts under the same id (the "session resumed" divider in a
            transcript). The full decision matrix is in the Session moduledoc.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Cancellation rewards a second look: killing a BEAM task does not kill the OS work
            under it — a <code class="font-mono">bash -c</code>
            and the tree it forked keep
            running through <code class="font-mono">Task.shutdown(:brutal_kill)</code>. So
            <code class="font-mono">cancel/1</code> is two-phase: tools that hold OS-level work
            register a cancel handle on their session, the session SIGTERMs every registered
            process tree, brutal-kills the turn task, then reaps survivors within a bounded
            grace window (SIGKILL), so no hung hook can block a cancel. One gap remains: a
            background process whose parent shell has already exited can't be found from that
            tree, and keeps running.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/agent/session.ex" label="session.ex" />
            <.source_link file="lib/stateagent/agent.ex" label="agent.ex (entry point)" />
            <.source_link file="lib/stateagent/agent/loop.ex" label="loop.ex (the turn executor)" />
          </div>
        </section>

        <section id="workspaces" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Projects, temporary workspaces, and restoration</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            Every session begins with an explicit execution context. A saved <strong>Project</strong>
            points at one canonical, symlink-resolved folder. The <strong>Temporary workspace</strong>
            choice instead creates a fresh repository-local
            <code class="font-mono">.tmp/&lt;session-id&gt;</code>
            directory that no other new session
            may reuse. The harness resolves this choice before it starts the runner and records
            exactly one <code class="font-mono">workspace.resolved</code>
            or <code class="font-mono">workspace.failed</code> outcome on the event spine.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            The event is the durable identity. On resume, caller choices are ignored: Stateagent
            folds the saved event, revalidates the folder, and passes the same Workspace struct to
            every runner callback. Native tools use its path directly; Claude and Codex launch
            with it as their cwd, and OpenCode receives it as the session directory. The
            Observatory reads those same events, so a replay still shows the effective project
            after the process has died—even if that Project record was later deleted.
          </p>
          <p id="directory-browser-boundary" class="text-sm leading-relaxed text-base-content/80">
            The Project editor's folder browser is a server-side convenience with a deliberately
            narrow disclosure boundary. It lists directories—not files or file contents—only
            beneath explicit, canonical browse roots. Defaults include the Stateagent repository,
            the runtime user's home, and mounted volumes when each is present and accessible;
            deployments can replace that list. Every click is canonicalized again, and traversal,
            stale paths, inaccessible folders, and symlinks that escape a root are rejected.
            Direct path entry remains available, and
            <code class="font-mono">Projects.canonical_directory/1</code>
            remains the final save-time authority.
          </p>
          <div class="rounded-box border border-warning/35 bg-warning/5 p-4 text-sm leading-relaxed text-base-content/75">
            <strong>A workspace is a working-directory boundary, not a filesystem sandbox.</strong>
            Relative paths start there, and the native file tools stay inside it, but Bash and the
            external runners can reach any path the server's user can.
            Permission policy and OS isolation are separate concerns.
          </div>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/projects.ex" label="projects.ex" />
            <.source_link
              file="lib/stateagent/projects/directory_browser.ex"
              label="directory_browser.ex"
            />
            <.source_link file="lib/stateagent/workspaces.ex" label="workspaces.ex" />
            <.source_link file="lib/stateagent/agent.ex" label="agent.ex (startup + resume)" />
          </div>
        </section>

        <section id="permission-gate" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">The permission gate</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            Before executing a tool whose module declares <code class="font-mono">requires_approval?() == true</code>, the loop calls an
            injected <code class="font-mono">:on_permission</code> callback and blocks. The
            Session's callback parks the loop task in a <code class="font-mono">GenServer.call</code>, registers the check as decidable, and
            only then emits the pending <code class="font-mono">permission.check</code> event —
            so anyone reacting to the event (the Allow/Deny card in a session view, a test) can
            decide without racing the registration. An undecided check times out to deny after
            five minutes; a denied call never executes, the model just receives an error result
            and the loop continues.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link
              file="lib/stateagent/agent/loop.ex"
              line={line(:authorize)}
              label="loop.ex authorize"
            />
            <.source_link
              file="lib/stateagent/agent/session.ex"
              line={line(:await_permission)}
              label="session.ex await_permission"
            />
          </div>
        </section>

        <section id="event-spine" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">The event spine</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            Every action in the system — LLM request and response (verbatim wire payloads), tool
            calls and results, permission checks, lifecycle — goes through one door: <code class="font-mono">Stateagent.Events.emit/3</code>, which fires telemetry,
            broadcasts on PubSub (per-session topic plus a firehose), and appends to an
            append-only table. <strong>The loop emits; everything else subscribes.</strong>
            The Observatory, the console logger, and the metrics are all just subscribers; the
            transcript you read on a session page is a pure fold over the event list, not a
            separate store.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/events.ex" line={line(:emit)} label="events.ex emit/3" />
            <.source_link file="lib/stateagent/events/transcript.ex" label="transcript.ex (the fold)" />
          </div>
        </section>

        <section id="streaming" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Streaming: tokens on the wire</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            By default the loop asks the provider for a streamed response
            (<code class="font-mono">"stream": true</code>
            travels in the verbatim request body — expand any
            <code class="font-mono">llm.request</code>
            to see it). The answer arrives as a Server-Sent Events feed: a
            run of <code class="font-mono" phx-no-curly-interpolation>data: {...}</code>
            lines, each one a <em>delta chunk</em>
            carrying only what changed — a few characters of the answer, a
            fragment of a tool call's arguments, a slice of a reasoning
            model's thinking — ending with <code class="font-mono" phx-no-curly-interpolation>data: [DONE]</code>. Each decoded chunk lands
            verbatim as an <code class="font-mono">llm.token</code>
            event (Raw events tab), so
            you can watch the model produce its answer piece by piece, and
            the wire record stays complete at chunk granularity. That is the
            provider-stability rule applied: only <code class="font-mono">llm.*</code>
            raw payloads are
            provider-specific, and a delta chunk is exactly what this
            provider said.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Fragments are re-assembled before anything acts on them: content
            slices concatenate, tool-call slices merge by their <code class="font-mono">index</code>
            until the arguments JSON is whole (a <code class="font-mono">tool.call</code>
            is never dispatched on a partial
            argument), and usage rides the final chunk because the request
            asked for it (<code class="font-mono" phx-no-curly-interpolation>stream_options.include_usage</code>).
            The assembled message + usage is emitted as the same
            <code class="font-mono">llm.response</code>
            shape as the non-streaming mode, so the transcript, stats, and
            resume see no difference. The volume is real — thousands of
            token events on a reasoning-model turn — so the guards live in
            the subscribers: the firehose excludes <code class="font-mono">llm.token</code>
            by default (toggle above the feed), and the session page folds
            token events in batches instead of once per chunk. A cancel
            mid-stream simply leaves token events with no <code class="font-mono">llm.response</code>;
            resume truncates the unfinished round, as it does for a
            mid-tool-call cancel.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link
              file="lib/stateagent/llm/chat_completions.ex"
              line={line(:stream)}
              label="stream_chat_completion"
            />
            <.source_link
              file="lib/stateagent/llm/chat_completions/stream.ex"
              label="stream.ex (SSE decode + assembly)"
            />
            <.source_link
              file="lib/stateagent/agent/loop.ex"
              line={line(:token)}
              label="loop.ex token emission"
            />
          </div>
        </section>

        <section id="system-prompt" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">The system prompt</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            Mechanism vs. policy again: the loop carries no behavior of its own, so the default
            behavior lives in a system prompt assembled fresh for each run —
            identity, environment facts (cwd, OS, date), tool guidance including the approval
            gate and truncation limits, behavioral rules, and the turn budget. Precedence: a
            per-call <code class="font-mono">system:</code>
            string wins, then the <code class="font-mono">:system_prompt</code>
            config override, then the assembled
            default; <code class="font-mono">system: false</code> sends no system message at all,
            for bare-loop experiments.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            There is no separate event for it: the prompt travels inside the request, so open any
            session's <em>Raw events</em>
            tab and expand the first <code class="font-mono">llm.request</code>
            — the exact text sent is in <code class="font-mono" phx-no-curly-interpolation>raw.messages[0]</code>. Resolution
            happens in the loop, not the Session, on purpose — see the next section.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/agent/system_prompt.ex" label="system_prompt.ex" />
            <.source_link
              file="lib/stateagent/agent/loop.ex"
              line={line(:system)}
              label="loop.ex :system opt"
            />
          </div>
        </section>

        <section id="agent-harness-boundary" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Agent runner vs. State Agent harness</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            The runner decides and reasons; the enclosing harness governs the session. They are
            shown as separate identities throughout the Observatory so a model request is never
            confused with an approval decision or an OS process execution.
          </p>
          <div id="ownership-diagram" class="grid gap-3 sm:grid-cols-2">
            <div class="rounded-box border border-info/40 bg-info/5 p-4">
              <h3 class="font-semibold text-info">Agent runner owns</h3>
              <p class="mt-2 text-sm text-base-content/70">
                Reasoning, model calls and dialect, continuation state, tool requests, and raw
                runner wire traffic.
              </p>
            </div>
            <div class="rounded-box border border-secondary/40 bg-secondary/5 p-4">
              <h3 class="font-semibold text-secondary">State Agent Harness owns</h3>
              <p class="mt-2 text-sm text-base-content/70">
                Session lifecycle, approval policy and pauses, execution boundary, cancellation,
                supervision, normalized persistence, replay, and presentation.
              </p>
            </div>
          </div>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/runner.ex" label="runner.ex (the contract)" />
            <.source_link file="lib/stateagent/agent/session.ex" label="session.ex (the harness)" />
          </div>
        </section>

        <section id="approval-timeline" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">A tool approval, actor by actor</h2>
          <ol class="space-y-2 rounded-box border border-base-300 bg-base-100 p-4 text-sm">
            <li id="approval-step-agent-requested">
              <strong>1. Agent requested:</strong> the runner chose a tool and arguments.
            </li>
            <li id="approval-step-harness-evaluated">
              <strong>2. Harness evaluated:</strong>
              State Agent applied policy and paused when approval was required.
            </li>
            <li id="approval-step-operator-decided">
              <strong>3. Operator decided:</strong> a person allowed or denied the exact request.
            </li>
            <li id="approval-step-tool-executed">
              <strong>4. Tool executed:</strong>
              only an allowed request crosses the execution boundary.
            </li>
            <li id="approval-step-result-returned">
              <strong>5. Result returned:</strong> the tool or OS process recorded its output.
            </li>
            <li id="approval-step-agent-resumed">
              <strong>6. Agent resumed:</strong>
              the runner received that result and began its next reasoning round.
            </li>
          </ol>
          <p class="text-xs text-base-content/60">
            Denial stops before execution. Live approval cards reveal later steps only after their
            corresponding normalized events have been recorded.
          </p>
        </section>

        <section id="runners" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">The runner seam</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            <code class="font-mono">Stateagent.Runner</code>
            is the explicit contract. The native
            loop implements it through <code class="font-mono">Runner.Native</code>, while Claude
            Code, Codex, and OpenCode implement the same first-turn, continuation, recovery, and
            cancellation seam. Their version-sensitive wire mappings live one layer lower in
            <code class="font-mono">Runner.*.Provider</code> modules, so provider releases can be
            accommodated without changing the harness contract. The Session only calls that contract and keeps ownership of idling,
            timeouts, lifecycle, and operator approval. Because every implementation emits the
            same normalized provenance, the Observatory uses one visual grammar for native and
            external runners without hiding their identities.
          </p>
          <p class="text-sm leading-relaxed text-base-content/70">
            External runners currently keep their own configured tool-permission policy. Every
            documented wire message is still captured as <code class="font-mono">runner.raw</code>;
            centralized approval bridging is intentionally deferred until a provider exposes a
            stable control channel.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link
              file="lib/stateagent/runner/native.ex"
              label="runner/native.ex"
            />
            <.source_link file="lib/stateagent/runner/provider.ex" label="runner/provider.ex" />
            <.source_link
              file="lib/stateagent/agent/session.ex"
              label="session.ex (stays runner-neutral)"
            />
          </div>
        </section>

        <section id="provider-compatibility" class="scroll-mt-24 space-y-4">
          <div class="space-y-2">
            <p class="text-xs font-semibold uppercase tracking-[0.18em] text-primary">
              Evidence, not promises
            </p>
            <h2 class="text-lg font-semibold">Provider compatibility has four layers</h2>
            <p class="text-sm leading-relaxed text-base-content/80">
              An installed provider, a reviewed fixture, and a launchable catalog are different
              facts. Fixtures preserve sanitized protocol history; automated tests replay those
              shapes without contacting providers; runtime discovery builds a fresh, runner-scoped
              catalog; and optional operator verification describes only the environment that was
              actually checked. A fixture version never becomes a blanket support range.
            </p>
          </div>

          <div id="provider-evidence-layers" class="grid gap-3 sm:grid-cols-2">
            <div
              id="provider-evidence-fixture"
              class="rounded-xl border border-base-300 bg-base-100 p-4"
            >
              <.icon name="hero-archive-box" class="size-5 text-primary" />
              <h3 class="mt-2 font-semibold">Reviewed fixture</h3>
              <p class="mt-1 text-sm text-base-content/70">
                Version-labelled, sanitized, historical, and never launchable.
              </p>
            </div>
            <div
              id="provider-evidence-automated"
              class="rounded-xl border border-base-300 bg-base-100 p-4"
            >
              <.icon name="hero-check-badge" class="size-5 text-success" />
              <h3 class="mt-2 font-semibold">Automated compatibility</h3>
              <p class="mt-1 text-sm text-base-content/70">
                Fixtures and stubs pass through today's parsers, adapters, and event assertions.
              </p>
            </div>
            <div
              id="provider-evidence-runtime"
              class="rounded-xl border border-base-300 bg-base-100 p-4"
            >
              <.icon name="hero-signal" class="size-5 text-info" />
              <h3 class="mt-2 font-semibold">Runtime discovery</h3>
              <p class="mt-1 text-sm text-base-content/70">
                Fresh provider capabilities determine what the chooser may launch now.
              </p>
            </div>
            <div
              id="provider-evidence-operator"
              class="rounded-xl border border-base-300 bg-base-100 p-4"
            >
              <.icon name="hero-user-circle" class="size-5 text-warning" />
              <h3 class="mt-2 font-semibold">Operator verification</h3>
              <p class="mt-1 text-sm text-base-content/70">
                Optional and explicitly authorized; confidence for one installation, not a global guarantee.
              </p>
            </div>
          </div>

          <div
            id="provider-compatibility-matrix"
            class="overflow-x-auto rounded-xl border border-base-300"
          >
            <table class="w-full text-left text-sm">
              <thead class="border-b border-base-300 bg-base-200/60">
                <tr>
                  <th class="px-4 py-3 font-semibold">Runner</th>
                  <th class="px-4 py-3 font-semibold">Reviewed evidence</th>
                  <th class="px-4 py-3 font-semibold">Live catalog</th>
                  <th class="px-4 py-3 font-semibold">Continuation</th>
                </tr>
              </thead>
              <tbody>
                <tr id="provider-compatibility-claude" class="border-b border-base-300">
                  <td class="px-4 py-3 font-medium">Claude Code</td>
                  <td class="px-4 py-3">2.1.0 stream JSON</td>
                  <td class="px-4 py-3">Installed help + documented catalog</td>
                  <td class="px-4 py-3">Opaque session ID</td>
                </tr>
                <tr id="provider-compatibility-codex" class="border-b border-base-300">
                  <td class="px-4 py-3 font-medium">Codex</td>
                  <td class="px-4 py-3">0.91.0 exec JSONL</td>
                  <td class="px-4 py-3">App-server model list</td>
                  <td class="px-4 py-3">Opaque thread ID</td>
                </tr>
                <tr id="provider-compatibility-opencode">
                  <td class="px-4 py-3 font-medium">OpenCode</td>
                  <td class="px-4 py-3">1.0.170 server HTTP</td>
                  <td class="px-4 py-3">Directory-scoped server catalog</td>
                  <td class="px-4 py-3">Opaque session ID</td>
                </tr>
              </tbody>
            </table>
          </div>

          <p
            id="provider-compatibility-fail-closed"
            class="rounded-xl border border-error/30 bg-error/5 p-4 text-sm leading-relaxed text-base-content/75"
          >
            Discovery and selection fail closed. Stale or unknown catalogs may remain visible for
            diagnosis, but cannot launch; broad permission consequences require confirmation, and
            OpenCode keeps provider-managed permission semantics. Provider adapters alone interpret
            continuation handles and opaque invocation values. Normalized events remain stable while
            exact provider wire stays observable as <code class="font-mono">runner.raw</code>.
          </p>
          <p class="text-xs text-base-content/60">
            Maintainers use the repository's provider compatibility document and
            <code class="font-mono">$provider-update</code> workflow for evidence review, upgrade
            cadence, stop conditions, and fixture promotion.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link
              file="lib/stateagent/runner/capability_discovery.ex"
              label="capability_discovery.ex"
            />
            <.source_link file="lib/stateagent/runner/provider.ex" label="provider adapter boundary" />
            <.source_link file="lib/stateagent/events.ex" label="events.ex" />
          </div>
        </section>

        <section id="model-selection" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Model capabilities and selection</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            Each runner publishes its own capability snapshot. A model's public ID is scoped to
            that runner, while the exact provider value stays opaque behind the runner boundary.
            The new-session chooser therefore never guesses that similarly named models are
            interchangeable and never submits provider-specific payloads. Changing the runner
            starts an asynchronous refresh; stale catalogs remain visible for diagnosis but are
            deliberately blocked from launch.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            When the session override is blank, resolution follows one explicit order:
            runner-specific default, harness default, then the default advertised by the current
            provider snapshot. The chooser shows the effective public ID and that source before
            launch. Unsupported, unknown, stale, or unavailable selections fail closed instead of
            silently switching models. The entire choice is observable before the runner starts:
            requested IDs, capability evidence, validation and fallback source, confirmation, and
            the final policy each receive a dedicated <code class="font-mono">selection.*</code>
            event. Their global event IDs are the durable order. Restoration purely folds the
            first completed <code class="font-mono">selection.resolved</code>; older logs remain
            compatible through their <code class="font-mono">session.started</code> snapshot.
          </p>
          <ol
            id="selection-launch-order"
            class={[
              "list-decimal space-y-1 pl-6 text-sm leading-relaxed text-base-content/75"
            ]}
          >
            <li><code class="font-mono">selection.requested</code></li>
            <li><code class="font-mono">selection.capabilities</code></li>
            <li>
              model, then permission-mode <code class="font-mono">selection.validated</code>
            </li>
            <li><code class="font-mono">selection.confirmation</code></li>
            <li><code class="font-mono">selection.resolved</code></li>
            <li><code class="font-mono">workspace.resolved</code></li>
            <li><code class="font-mono">session.started</code></li>
          </ol>
          <p
            id="selection-rejection-boundary"
            class={[
              "rounded-xl border border-error/30 bg-error/5 p-4 text-sm leading-relaxed",
              "text-base-content/75"
            ]}
          >
            A rejected preview, stale value, unsupported ID, missing confirmation, or changed
            restoration fingerprint ends at <code class="font-mono">selection.rejected</code>.
            No workspace is materialized and no provider process or request begins.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Before discovery, Stateagent purely derives the exact target workspace without creating
            a temporary directory or emitting lifecycle events. Directory-aware catalogs therefore
            read the selected project's configuration: Claude reads that project's
            <code class="font-mono">.claude</code>
            settings and OpenCode receives the same canonical directory it will execute in. Project
            changes refresh both catalogs. Only after fresh selection and permission checks pass may
            the workspace be created and <code class="font-mono">workspace.resolved</code> emitted.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Claude Code models make the stability choice explicit. <strong>Latest aliases</strong>
            such as <code class="font-mono">sonnet</code>
            may advance when Claude Code updates; <strong>pinned versions</strong>
            such as <code class="font-mono">claude-sonnet-5</code>
            identify one exact release. Claude Code does not expose a stable non-interactive model
            list, so Stateagent combines aliases observed in the installed CLI help with a
            versioned catalog from Claude Code's model documentation. Locally observable
            <code class="font-mono">availableModels</code> restrictions and documented custom
            model values narrow that catalog. Account entitlement is not probed or claimed, and
            every selected full ID is preserved unchanged for validation, persistence, and the
            runner invocation boundary.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            A public ID alone cannot prove that provider behavior stayed the same. New selection
            snapshots therefore carry a non-secret SHA-256 semantic fingerprint. It covers hashed
            opaque provider mappings, model metadata, permission consequences, and the capability
            source's kind, version, and content identity—never the raw provider values themselves.
            Preview and restoration reject a changed fingerprint even when IDs and display sources
            still look identical. Older schema-v1 snapshots remain resumable with their historical
            ID/source checks; every newly created session uses the stronger schema-v2 contract.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Provider discovery evidence remains available in the raw event feed so an operator can
            explain a catalog decision. Before persistence, secret-bearing keys such as tokens,
            authorization headers, passwords, and API keys are recursively redacted. Exact opaque
            invocation values never cross the adapter boundary: selection events show a redacted
            adapter-private marker tied to the semantic fingerprint, while provider wire traffic
            retains its existing <code class="font-mono">llm.*</code>
            or <code class="font-mono">runner.raw</code> visibility.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/runner/capabilities.ex" label="capabilities.ex" />
            <.source_link
              file="lib/stateagent/runner/claude/discovery.ex"
              label="claude/discovery.ex"
            />
            <.source_link
              file="lib/stateagent/runner/claude/settings.ex"
              label="claude/settings.ex"
            />
            <.source_link
              file="lib/stateagent/runner/selection_policy.ex"
              label="selection_policy.ex"
            />
            <.source_link
              file="lib/stateagent/runner/selection_fingerprint.ex"
              label="selection_fingerprint.ex"
            />
            <.source_link
              file="lib/stateagent_web/live/observatory/sessions_live.ex"
              label="sessions_live.ex"
            />
          </div>
        </section>

        <section id="delegation" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Delegation: policy, routing, and replay</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            A delegation is a bounded request for a child harness run. Before it launches, the
            router evaluates every observed candidate against task requirements and the effective
            policy. Policy is layered from global through project and session to the individual
            dispatch. A disallow is accumulated at every layer: no narrower override can make a
            prohibited harness or model eligible again. Cost, speed, and quality are soft signals;
            forced, preferred, and avoided choices shape the deterministic ranking.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Automatic routing selects one unambiguous eligible candidate. Ask-first and manual-only
            instead require an explicit operator decision, and a per-dispatch override is recorded
            with that decision. The Routing page previews the policy without probing a provider or
            launching a process, so its list is an explanation of the eventual choice—not an action.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Recursive runs share one lifecycle-owned tree budget. A child inherits the same maxima,
            advances depth by one, and cannot replace its lineage or raise either limit. Each admitted
            dispatch permanently consumes one unit—even when routing finds no candidate, launch fails,
            or the run is cancelled—while only a request that could not be recorded releases its
            provisional reservation. The request events restore that accounting after restart.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            The parent session records request, candidate evaluations, selection, operator decision,
            launch, progress, cancellation, failure, and completion on the event spine. The run tree
            in session detail folds those events, which means a restored page shows the same requested
            and effective harness/model, rationale, and bounded result even after the lifecycle process
            has disappeared. The Cancel button is merely a command into that lifecycle boundary; it
            never mutates the tree directly.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link file="lib/stateagent/delegation/preferences.ex" label="preferences.ex" />
            <.source_link file="lib/stateagent/delegation/router.ex" label="router.ex" />
            <.source_link file="lib/stateagent/delegation/events.ex" label="events.ex (fold)" />
            <.source_link file="lib/stateagent/delegation/lifecycle.ex" label="lifecycle.ex" />
          </div>
        </section>

        <section id="permission-selection" class="scroll-mt-24 space-y-3">
          <h2 class="text-lg font-semibold">Runner-specific permission selection</h2>
          <p class="text-sm leading-relaxed text-base-content/80">
            Permission modes are runner-scoped capabilities, just like models. The chooser shows
            only the current runner's public mode IDs and describes filesystem, command-approval,
            and network consequences using neutral metadata. Those descriptions are comparisons,
            not a claim that Native, Claude Code, Codex, and OpenCode enforce identical sandboxes
            or approval policies. Provider-native values remain opaque behind each runner adapter.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Resolution is independent from model resolution but uses the same precedence: explicit
            session override, runner default, harness default, then an advertised provider default.
            A mode whose metadata requires confirmation or materially permits unrestricted files,
            commands without approval, or network access without approval needs a deliberate
            checkbox confirmation. The acknowledgement is bound to the freshly resolved runner,
            permission mode, semantic fingerprint, and exact target workspace. It resets when the
            runner, model, mode, project, defaults, or catalog changes and is checked again by the
            public Agent boundary on submit; safe modes need no acknowledgement. Catalog drift,
            stale capabilities, unsupported IDs, and direct-caller confirmation bypasses all fail
            closed before a workspace or runner starts.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            The requested permission-mode ID and effective ID/source share one versioned selection
            snapshot with the model. Session detail and restoration fold the first completed
            <code class="font-mono">selection.resolved</code>
            event without probing the provider or consulting defaults that may have changed later.
            Historical logs fall back to their <code class="font-mono">session.started</code>
            snapshot.
          </p>
          <p class="text-sm leading-relaxed text-base-content/80">
            Every first, continued, and restored turn carries the same validated policy to its
            owning adapter. Only there are the opaque values translated: Native selects the exact
            API model while retaining the harness approval gate; Claude receives independent
            <code class="font-mono">--model</code>
            and <code class="font-mono">--permission-mode</code> arguments; Codex receives its model,
            sandbox, and approval policy; and OpenCode receives its provider/model selector while
            retaining the server's provider-managed permissions. Competing legacy options fail
            before provider work begins. Claude and Codex reject every non-empty raw CLI argument
            list on this policy-bound path because config and workspace carriers can change model,
            provider, or permission behavior indirectly; the rejection never includes the opaque
            argument value. Ambient configuration therefore cannot contradict the persisted policy
            silently.
          </p>
          <div
            id="selection-runner-semantics"
            class={["overflow-x-auto rounded-xl border border-base-300"]}
          >
            <table class={["w-full text-left text-sm"]}>
              <thead>
                <tr class={["border-b border-base-300 bg-base-200/60"]}>
                  <th class={["px-4 py-3 font-semibold"]}>Runner</th>
                  <th class={["px-4 py-3 font-semibold"]}>Exact model translation</th>
                  <th class={["px-4 py-3 font-semibold"]}>Permission translation</th>
                  <th class={["px-4 py-3 font-semibold"]}>Discovery fallback</th>
                </tr>
              </thead>
              <tbody>
                <tr id="selection-runner-native" class={["border-b border-base-300"]}>
                  <td class={["px-4 py-3 font-medium"]}>Native</td>
                  <td class={["px-4 py-3"]}>OpenAI-compatible request model</td>
                  <td class={["px-4 py-3"]}>Harness approval gate</td>
                  <td class={["px-4 py-3"]}>Configured model only</td>
                </tr>
                <tr id="selection-runner-claude" class={["border-b border-base-300"]}>
                  <td class={["px-4 py-3 font-medium"]}>Claude Code</td>
                  <td class={["px-4 py-3"]}><code class="font-mono">--model</code></td>
                  <td class={["px-4 py-3"]}>
                    <code class="font-mono">--permission-mode</code>
                  </td>
                  <td class={["px-4 py-3"]}>Installed-version curated catalog</td>
                </tr>
                <tr id="selection-runner-codex" class={["border-b border-base-300"]}>
                  <td class={["px-4 py-3 font-medium"]}>Codex</td>
                  <td class={["px-4 py-3"]}><code class="font-mono">--model</code></td>
                  <td class={["px-4 py-3"]}>Sandbox + approval policy or bypass flag</td>
                  <td class={["px-4 py-3"]}>Curated catalog</td>
                </tr>
                <tr id="selection-runner-opencode">
                  <td class={["px-4 py-3 font-medium"]}>OpenCode</td>
                  <td class={["px-4 py-3"]}>
                    <code class="font-mono">providerID/modelID</code>
                  </td>
                  <td class={["px-4 py-3"]}>Provider-managed</td>
                  <td class={["px-4 py-3"]}>None—inventing providers is unsafe</td>
                </tr>
              </tbody>
            </table>
          </div>
          <p class="text-sm leading-relaxed text-base-content/80">
            Launch confirmation and runtime tool approval are different gates. Confirmation
            accepts one resolved permission policy before launch. Later, a native tool request may
            still pause for an operator decision; denial records a causal <code class="font-mono">permission.check</code>, never executes the tool, returns a
            synthetic error result to the model, and lets the turn continue.
          </p>
          <div class="flex flex-wrap gap-2">
            <.source_link
              file="lib/stateagent/runner/capabilities/permission_mode.ex"
              label="permission_mode.ex"
            />
            <.source_link
              file="lib/stateagent/runner/selection_policy.ex"
              label="selection_policy.ex"
            />
            <.source_link file="lib/stateagent/selections.ex" label="selections.ex (event fold)" />
            <.source_link
              file="lib/stateagent_web/live/observatory/components.ex"
              label="components.ex"
            />
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
