import {BrowserHost} from "./host.js";

const host = new BrowserHost({api:browser});

browser.runtime.onMessage.addListener(async message => {
  if (message?.kind === "ui_status") return host.status();
  if (message?.kind === "ui_save_connect") { await host.saveSettings(message.settings); await host.connect(); return host.status(); }
  if (message?.kind === "ui_disconnect") { host.disconnect(); return host.status(); }
  if (message?.kind === "ui_attach") { await host.attach(); return host.status(); }
  if (message?.kind === "ui_attach_after_grant") { host.attachAfterGrant(message); return host.status(); }
  if (message?.kind === "ui_cancel_attach") { host.cancelAttachAfterGrant(); return host.status(); }
  if (message?.kind === "ui_detach") { host.detach(); return host.status(); }
});
browser.tabs.onRemoved.addListener(tabId => host.tabRemoved(tabId));
browser.tabs.onUpdated.addListener((tabId, change) => host.tabUpdated(tabId, change));
browser.permissions.onRemoved.addListener(() => host.permissionsChanged());
browser.permissions.onAdded.addListener(added => host.permissionsAdded(added));

host.start();
