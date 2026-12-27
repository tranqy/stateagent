# Stateagent Firefox host probe

This is a dependency-free Firefox 126+ Manifest V2 feasibility extension. It is an ephemeral executor: Stateagent remains authoritative for requests, deadlines, generations, permissions, events, and screenshot evidence.

Operating it against a dev server (pairing, re-pairing, origin grants, failure codes): see the [browser-host operator guide](../../docs/browser-host-operator-guide.md).

## Temporary installation and probe

1. Open `about:debugging`, choose **This Firefox**, then **Load Temporary Add-on** and select `manifest.json` in this directory.
2. Open an ordinary `http` or `https` page and click the extension toolbar button.
3. Enter the Stateagent URL and one-time pairing code, then connect.
4. Click **Attach selected tab**. This proposes the selected tab to Stateagent; the extension does not attach locally until Stateagent authorizes ownership and issues the matching `browser_attach` request. Checking **Keep access to this origin** makes a narrow optional origin-permission request from this user gesture; it does not grant every site.
5. Exercise status, navigation, snapshot, and screenshot from Stateagent. The popup exposes the capability snapshot frozen for the connection.

Changing an optional origin grant disconnects and reconnects the host so Stateagent receives a new hello, capability snapshot, and connection generation. A tab navigation invalidates the attachment/document identity and emits a host event; callers must attach again rather than reuse Firefox's numeric tab ID.

Run dependency-free unit tests with `npm test` from this directory.

## Honest limitations

- `activeTab` access comes only from the explicit toolbar gesture and may be lost when the target navigates to another origin. Firefox permission prompts must originate from a user action ([`activeTab`](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/permissions#activetab_permission), [`permissions.request`](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/permissions/request)).
- Privileged pages such as `about:` targets do not permit ordinary content-script access ([content-script restrictions](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/Content_scripts#restricted_domains)). Cross-origin or otherwise unavailable frames are represented as inaccessible evidence, not silently omitted.
- Snapshots are bounded DOM/ARIA-derived approximations, not Firefox's internal accessibility tree. Open shadow roots are traversed when exposed; closed roots are inaccessible.
- Screenshots use [`tabs.captureVisibleTab`](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/captureVisibleTab), so only the visible active tab can be captured. Bytes are sent through a bounded, one-shot Stateagent artifact grant and never placed in protocol event payloads.
- The extension offers no arbitrary JavaScript evaluation, mutation/synthetic-input tools, native-input fidelity, recording, or general CDP/debugger transport. Script injection uses [`scripting.executeScript`](https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/scripting/executeScript).
- Temporary installations are development-only and disappear when Firefox restarts ([temporary installation](https://extensionworkshop.com/documentation/develop/temporary-installation-in-firefox/)). Distribution requires Mozilla signing ([signing and distribution](https://extensionworkshop.com/documentation/publish/signing-and-distribution-overview/)).
