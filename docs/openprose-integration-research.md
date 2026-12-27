# OpenProse integration research

Researched 2026-09-18 against first-party documentation and source. This is a
design investigation, not an implementation or a verified compatibility claim.

## What OpenProse currently means

OpenProse defines Markdown contracts (`*.prose.md`) for standing responsibilities.
`Maintains` describes published truth, `Requires` declares subscriptions, and
`Continuity` identifies wake sources. Optional ProseScript handles imperative
choreography. The current vocabulary replaces the earlier service/system and
judge-loop model; runtime-contract 2 abandoned old ledgers rather than migrating
them. The project explicitly says benchmarks remain pending.
[Language overview](https://github.com/openprose/prose)

There are two relevant ways to run it. Installing the skill lets an existing
Claude Code, Codex CLI, or OpenCode session interpret the language; `prose run`
is then a session instruction, not a shell executable.
[Setup](https://docs.prose.md/setup)

Reactor is a separate TypeScript SDK and CLI implementing deterministic
reconciliation: compile contracts, compare contract/input fingerprints, render
changed nodes, validate and publish outputs, and propagate material changes.
Failures preserve previously published truth. It is explicitly alpha with no
compatibility guarantees. Sample token savings are synthetic replay data, not
measured production results.
[Reactor overview](https://github.com/openprose/reactor)

## Concrete integration seam

The SDK exposes `adapters.renderBackend`, whose `runSession(request)` returns a
structured completion/failure signal and token usage. Reactor retains prompt
composition, workspace preparation, output harvesting, cost mapping, and its
reconciler. The default session implementation uses the OpenAI Agents SDK;
the default provider path is OpenRouter. Replacing it is supported.
[SDK](https://github.com/openprose/reactor/blob/main/packages/reactor/README.md)

The request contains instructions, model settings, tools, output schema, input,
node context, turn cap, and cancellation. This is an in-process TypeScript port,
not an existing network protocol: tools and context contain executable objects.
A Stateagent bridge would have to translate tool invocation, workspace access,
structured completion, cancellation, and usage, rather than merely forward a
prompt. Nested helpers are the backend's responsibility.
[Render port source](https://github.com/openprose/reactor/blob/main/packages/reactor/src/adapters/agent-render/render-backend.ts)

Compilation has its own `compile` configuration and provider/session path; using
a custom render backend does not automatically route compilation through that
backend. Substrate storage, world-model, ledger, clock, and ingress connectors
are separately injectable.
[Facade source](https://github.com/openprose/reactor/blob/main/packages/reactor/src/sdk/facade.ts)

## Persistence and practical limits

The skill specifies filesystem, ephemeral context, SQLite, and PostgreSQL state
backends. Durable runs snapshot contracts and compiled intent, preserving a
canonical published model and append-only receipts. These specifications should
not be confused with completed Reactor database adapters.
[State specifications](https://github.com/openprose/prose/blob/main/skills/open-prose/state/README.md)

Reactor reconstructs memo state from its durable ledger after a clean restart.
Its adoption contract excludes PostgreSQL parity, hosted production ingress,
quality guarantees, and unbounded ledgers without external compaction. This is
not evidence of exactly-once external effects or recovery of an interrupted
provider session. Node 20+ is required.
[Adoption contract](https://github.com/openprose/reactor/blob/main/packages/reactor/ADOPTION.md)
[SDK persistence](https://github.com/openprose/reactor/blob/main/packages/reactor/README.md)

Receipts currently provide chain consistency, not cryptographic authentication
or complete artifact tamper detection; they also lack actor/timestamp fields.
Stateagent would still need its own event history for operational attribution.
[Receipt limitations](https://github.com/openprose/reactor#honest-status-harness)

## Integration implications — assessment, not upstream claims

- A skill-only pilot can test whether explicit contracts improve real work using
  an existing provider session. It does not automatically expose each contract
  node as a Stateagent delegation or create an unattended service.
- A native integration could supervise a Node Reactor process and implement its
  render backend through Stateagent delegation. Reactor would own dependency
  reconciliation and published artifacts; Stateagent would own provider runs,
  permission decisions, cancellation, and the user-facing history.
- The product opportunity is reusable standing work: e.g. maintain a codebase
  evidence map and refresh affected analyses after source changes. A chat-only
  workflow gets less benefit from continuous reconciliation.
- First evaluate one bounded workflow for useful output, unchanged-input skips,
  changed-input propagation, failure visibility, and actual token/latency costs.
  Keep source and runtime versions pinned during the experiment.
