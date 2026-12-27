# Golden provider fixtures

The reviewed corpus in `priv/provider_fixtures` freezes representative Claude
Code, Codex, and OpenCode protocol shapes without contacting a provider. Run:

```console
mix provider.fixtures.validate
mix test test/stateagent/provider_fixture_test.exs
```

The validator does not boot the Stateagent application, Repo, endpoint, or any
provider process. It reports the provider/version file and object path for each
failure. Tests pass fixture records directly through the existing provider
parsers; the broader adapter suites continue to exercise injected command,
Codex app-server, and Req boundaries.

## Layout and identity

`manifest.json` is schema version 1 and is sorted by provider, version,
protocol, and fixture name. Each entry records:

- provider and explicit upstream provider version;
- protocol surface and fixture name, which together form a unique identity;
- `current` or `historical` status;
- relative file path, evidence source, and review issue.

Fixture files repeat that identity and contain only a deterministic `data`
envelope. They contain no collection time, host name, absolute path, provider
configuration, or private invocation selector. JSON wire records are stored as
parsed values so formatting changes in an upstream JSONL/NDJSON stream do not
create meaningless diffs; adapter tests re-encode each record as one line when
exercising NDJSON boundaries.

## Refresh workflow

1. Run `mix provider.probe` separately to produce a staging artifact. Supplying
   a sample is explicit, capped at 2 MiB, and never asks a model to generate a
   conversation. See `docs/provider-probes.md`.
2. Reject the refresh if the staging artifact is `unavailable`, malformed,
   capped, timed out, or HTTP-failed. Probe artifacts always remain
   `launchable: false`; a fixture is evidence, never a runtime selection.
3. Manually review the recursive sanitizer output. Remove credential-bearing
   keys and header/cookie maps entirely; do not check in redaction placeholders.
   Remove `provider_value`, invocation arguments/values, and other opaque
   adapter-private carriers. Public model and permission IDs stay runner-scoped.
4. Add a new version directory and manifest entries. Keep the previous shape as
   `historical` when replay compatibility is intentional. Never edit an old
   version to disguise upstream drift.
5. Run the validator and focused compatibility test, then review the semantic
   manifest/fixture diff. Re-encoding decoded fixtures with
   `Stateagent.ProviderProbe.Artifact.encode!/1` must produce identical bytes.

Validation fails closed for unsupported schemas, duplicate identities, missing
provenance, mismatched manifest/file identity, malformed JSON, absolute user
paths, recursive credential carriers, header/cookie maps, adapter-private
invocation values, and unavailable evidence marked current. Raw JSONL/NDJSON is
accepted only by the bounded staging probe; malformed lines never reach
this parsed golden corpus.

The current Codex fixtures preserve both surfaces: normalized command,
MCP, and web-search items (including failed command and MCP results), plus
historical legacy records that remain observable as raw wire without acquiring
invented normalized semantics.

Update automation and upgrade cadence do not belong in this fixture loader. See
the [provider compatibility](provider-compatibility.md) document for both.
