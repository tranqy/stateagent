# Provider protocol probes

`mix provider.probe` records bounded, sanitized protocol evidence for Claude
Code, Codex, and an already-running OpenCode server. It makes no model request,
does not start OpenCode, and never writes provider configuration or the
Stateagent database. The Mix task starts only Req and an isolated cancellation
registry; it does not boot the Stateagent supervision tree, Repo, migrations,
endpoint, or development server.

```console
mix provider.probe
mix provider.probe --provider codex
mix provider.probe --provider codex --sample codex:/tmp/codex-1.2.3.ndjson
mix provider.probe --provider claude --provider opencode --output tmp/provider-probes
mix provider.probe --provider opencode --opencode-url http://127.0.0.1:4096
```

Claude Code and Codex must be on `PATH` when selected. OpenCode is queried with
Req at `/global/health`, `/config/providers`, and `/config`; it must already be
listening at the configured loopback URL. CLI probes use one total timeout,
per-line and total-output caps, and process-tree cleanup. Codex capability
discovery additionally bounds JSON-RPC line count and bytes.

`--sample PROVIDER:PATH` is repeatable and accepts JSON, JSONL, or NDJSON files
up to 2 MiB each. Supplying samples is explicit: the command never generates a
billable conversation to obtain them. Capture samples separately with the
provider's own bounded, non-destructive workflow, then pass the files here for
validation and sanitization.

Artifacts are staged at
`tmp/provider-probes/<provider>/<sanitized-version>.json` by default. They use
schema version 1 and contain `provider`, installed `version`, `status`,
`launchable`, bounded `evidence`, and sanitized optional `samples`. Map keys are
sorted recursively and volatile timestamps are omitted, so unchanged inputs
produce byte-identical files. Every probe artifact has `launchable: false`:
these are evidence for fixture curation, not a runtime capability catalog.
Any missing executable, unsupported/malformed wire shape, timeout, output cap,
or HTTP failure makes the snapshot `unavailable`; consumers must never promote
such a refresh to a current/launchable catalog.

Sanitization recursively replaces credential-bearing keys (including API/access
keys, authorization, cookies, passwords, tokens, secrets, credential carriers,
and header maps). Adapter-private `provider_value`/invocation carriers receive a
distinct marker. Sanitization happens before artifact encoding. Do not put a
raw probe staging directory under version control without reviewing it for new
provider-specific credential carriers.

Successful, manually reviewed output is copied by hand into the curated,
version-labelled golden fixtures, which carry the compatibility assertions. This
command intentionally owns only evidence generation and
validation. Automated sample wire is supplied in-memory and includes normalized
and legacy Codex command, MCP, and web-search shapes plus failed command/MCP
results.

See `docs/provider-fixtures.md` for the checked-in corpus, fail-closed validator,
and manual promotion workflow.
