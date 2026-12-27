# Browser-host operator guide

Operating the Firefox browser-host extension (`browser_extension/firefox/`) against a Stateagent dev server: pairing, re-pairing, origin grants, and what each failure code means.

Pairing, attaching, snapshot, screenshot and detaching were checked by hand in Firefox 163 on 2026-12-27. Navigation and reconnecting after a server restart have only been tested with a simulated browser in version 0.3.0. This is an experiment: agents have no browser tools, so you drive the tab from IEx.

## Pairing

1. Start the server with an IEx prompt: `iex -S mix phx.server`. (`scripts/server attach` shows a log, not a prompt.) Then create a one-time pairing code: `Stateagent.Browser.Broker.issue_pairing()`.
   - **The code expires after 120 seconds.** Paste it immediately.
   - Pairing is intentionally ephemeral: codes are single-use, in-memory, and never persisted.
2. In Firefox, load the extension via `about:debugging` → **This Firefox** → **Load Temporary Add-on**, then click the extension toolbar button.
3. Enter the Stateagent URL and the pairing code, then press **Save & connect**.
   - When saving, Firefox prompts for a **server origin host permission** (`<server-origin>/*`). Accept it — the artifact-upload fetch (screenshots) is the extension's one plain-HTTP call to the server and fails with `permission_revoked`/network errors without it.
4. On success the extension stores `host_id` + bearer credential locally and drops the pairing code. The credential hash is persisted server-side, so the extension reconnects by itself after a server restart.

The pairing code and credential are sent in the channel join message, never in the WebSocket URL, so they do not appear in proxy or access logs. The extension keeps a credential for the exact origin (scheme, host and port) that issued it. **Entering a different server URL discards the credential and needs a new pairing code**, and so does going back.

Update the extension and the server together: load the extension from the same checkout that the server runs from.

## Attach a tab (and the origin grant checkbox)

1. Open an ordinary `http`/`https` page and click the extension toolbar button.
2. Click **Attach selected tab**. This *proposes* the tab to Stateagent — the extension does not attach locally until Stateagent issues the matching `browser_attach` request. Nothing does that for you; see [Use the tab from IEx](#use-the-tab-from-iex).
3. Check **Keep access to this origin** before attaching if you want screenshots to work beyond the initial gesture. `tabs.captureVisibleTab` requires an origin permission; the checkbox makes that narrow optional-permission request from the user gesture. **Both prompts (server origin + this one) must be accepted or screenshots fail.**
   - Firefox closes the popup when it shows the prompt. Once you allow it, the extension reconnects and proposes the tab by itself, so you don't need to press Attach again. Stay on that tab for a moment after you answer: if another tab is active, nothing is attached.
4. The proposal expires broker-side after **30 seconds** (denied as `proposal_expired`). Re-click Attach to mint a fresh proposal. While the popup is open it shows whether the tab is waiting, attached or no longer proposed.
5. A navigation replaces the document identity (`target_replaced`); Stateagent must attach again rather than reuse the old attachment/document ids.

Changing any optional origin grant disconnects and reconnects the host so Stateagent receives a fresh capability snapshot and connection generation.

## Use the tab from IEx

Within 30 seconds of clicking **Attach selected tab**, accept the proposal:

```elixir
alias Stateagent.Browser.Broker

%{payload: %{"host_id" => host_id, "attach_proposal_id" => proposal_id}} =
  Stateagent.Events.Sessions.recent_events(50)
  |> Enum.find(&(&1.payload["state"] == "proposed"))

{:ok, tab} =
  Broker.request("browser-test", host_id, "browser_attach", %{
    "user_gesture" => true,
    "attach_proposal_id" => proposal_id
  })
```

`"browser-test"` is a session ID you choose; the events appear under it in the Observatory. The tab now belongs to that session, so use the same ID for each request:

```elixir
target = Map.take(tab, ["attachment_id", "document_id"])
{:ok, snapshot} = Broker.request("browser-test", host_id, "browser_snapshot", target)
```

A screenshot needs a one-time upload grant. Its request ID and deadline must match the ones given to the request. When you pass options like these, name the broker first:

```elixir
request_id = "shot-#{System.unique_integer([:positive])}"
deadline_ms = System.system_time(:millisecond) + 15_000

upload = %{
  "upload_id" => "upload-#{request_id}",
  "grant_ref" => Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
  "request_id" => request_id,
  "max_bytes" => 10_000_000,
  "media_types" => ["image/png"],
  "expires_at" => deadline_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
  "deadline_ms" => deadline_ms
}

{:ok, shot} =
  Broker.request(Broker, "browser-test", host_id, "browser_screenshot",
    Map.put(target, "artifact_upload", upload),
    request_id: request_id,
    deadline_ms: deadline_ms
  )

artifact = Stateagent.Browser.Artifacts.get(shot["artifact_receipt"]["artifact_ref"])
File.write!("screenshot.png", artifact.bytes)
```

The tab must be the visible one in its window. The picture is also kept in the database.

`browser_navigate` takes the same target plus a `"url"`. It returns a new `"document_id"`; use that one from then on. If the page navigates in any other way, attach again. `browser_detach` takes only the `"attachment_id"`.

## Re-pair

Required only when the stored credential is genuinely invalid, not after an ordinary server restart:

- The server database was reset/dropped (persisted host rows are gone).
- The host was revoked server-side (`Stateagent.Browser.Broker.revoke(host_id)`). `:ok` means the revocation is saved. `{:error, %{"code" => "unavailable"}}` means the host is cut off now but the change may not survive a server restart: run it again until it returns `:ok`.
- The extension was pointed at a different server URL.
- The extension's storage was cleared.

When the server ends a connection (the host was revoked, or its credential was used by another connection), the popup shows Disconnected and why, and does not reconnect by itself.

Re-pair flow: mint a fresh pairing code, paste it in the popup, and save — submitting a pairing code clears the stored `host_id`/credential first, so the orphaned credential cannot shadow the fresh code.

Pairing again creates a new host with a new `host_id`. **The previous host's credential stays valid until you revoke it** with `Stateagent.Browser.Broker.revoke(old_host_id)`. Do that whenever the old credential may have been exposed, or its browser profile is no longer yours.

## Failure codes

Errors arrive as structured codes on `browser.request.failed` events and tool replies. `details.detail` carries the precise server-side validation message where present.

| Code | Meaning | Operator action |
|---|---|---|
| `disconnected` | No host is connected to the broker | Load/open the extension popup and connect |
| `unavailable` | Broker-internal failure (event write failed, capacity) | Retry; check server logs |
| `restricted` | Firefox does not expose the target, or the attach lacks a valid proposal | Ordinary `http(s)` pages only; check the `permission.check` event's `reason` |
| `proposal_expired` | The attach proposal passed its 30s broker-side expiry | Click Attach again |
| `stale` | Attachment/document identity no longer current | Re-attach |
| `timed_out` | In-flight request exceeded its deadline (failure event emitted) | Retry; check the host was responsive |
| `invalid_deadline` | Request deadline was already past at dispatch (no events emitted) | Caller clock or deadline math is wrong |
| `not_attached` | Operation requires an attachment, or you clicked **Detach** while it ran | Attach a tab first |
| `permission_required` | Navigate target origin not granted | Grant the origin, or attach via user gesture |
| `permission_revoked` | Origin permission withdrawn, or server-origin grant missing for upload | Re-accept the permission prompts (attach checkbox + popup save) |
| `tab_closed` | Attached tab was closed | Re-attach |
| `target_replaced` | The attached document was replaced (navigation) | Re-attach |
| `frame_inaccessible` | Cross-origin/privileged frame is evidence-only, not an error path | Expected for embedded cross-origin content |
| `malformed_message` | Envelope failed protocol validation | Bug: protocol drift between host and server |
| `malformed_params` | Request params failed operation validation | See `details.detail`; usually a tool/client bug |
| `missing_grant` | Screenshot arrived without a usable `artifact_upload` grant | Server issued the request wrongly; check broker |
| `artifact_too_large` | Screenshot exceeds the bounded grant | Lower viewport/density expectations |
| `duplicate_conflict` | Request id reused with different content, or host already busy | Retry with a fresh request id |
| `outcome_unknown` | Connection died mid-request; result may or may not have applied | Check state, then retry |
| `unsupported_protocol` / `unsupported_operation` | Version/operation mismatch | Update extension or server |
| `internal_executor_error` | Unexpected host-side failure | Check `browser_extension/firefox` console |

## Where to look when debugging

- Observatory session view: `browser.*` events (permission checks, request lifecycle, wire traffic, artifact receipts) render from the event spine.
- Extension console: `about:debugging` → the extension → **Inspect** (background page logs executor errors).
- Pairing/proposal TTL facts and timing races are pinned deterministically in `test/stateagent/browser/broker_fake_clock_test.exs`.
