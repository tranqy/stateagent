const form = document.querySelector("#connection-form"), error = document.querySelector("#error");
let cachedOrigin=null, cachedTabId=null, originGranted=false, refresh=null, wasAwaiting=false;
async function send(message) { error.textContent = ""; try { const value = await browser.runtime.sendMessage(message); render(value); return value; } catch (caught) { error.textContent = caught.message || String(caught); } }
async function render(status) {
  if (!status) return;
  document.querySelector("#connection").textContent = status.connecting ? "Connecting…" : status.connected ? "Connected" : "Disconnected";
  document.querySelector("#target").textContent = status.awaiting ? "Attachment proposed; awaiting Stateagent authorization…"
    : status.attachment ? status.attachment.url
    : status.attaching ? "Permission granted; attaching…"
    : wasAwaiting ? "No tab attached. If Stateagent did not accept it in time, press Attach again." : "No tab attached";
  wasAwaiting = Boolean(status.awaiting) || (wasAwaiting && !status.attachment);
  document.querySelector("#capabilities").textContent = status.capabilities ? JSON.stringify(status.capabilities,null,2) : "Not announced";
  if (status.notice) error.textContent = status.notice;
  // Stateagent accepts or drops the proposal later, without telling the popup.
  clearTimeout(refresh);
  if (status.awaiting || status.attaching) refresh = setTimeout(async () => { try { render(await browser.runtime.sendMessage({kind:"ui_status"})); } catch (caught) { error.textContent = caught.message || String(caught); } }, 1000);
}
form.addEventListener("submit", async event => { event.preventDefault();
  const button = document.querySelector("#connect"), code = document.querySelector("#pairing-code");
  button.disabled = true;
  try {
    const baseUrl = document.querySelector("#base-url").value;
    const granted = await browser.permissions.request({origins:[`${new URL(baseUrl).origin}/*`]});
    if (!granted) throw new Error("Server host permission was not granted; artifact upload will fail");
    const status = await send({kind:"ui_save_connect",settings:{baseUrl,pairingCode:code.value}});
    if (status?.connected) code.value = "";
  } catch (caught) { error.textContent = caught.message || String(caught); }
  finally { button.disabled = false; }
});
document.querySelector("#attach").addEventListener("click", async () => {
  try {
    if (document.querySelector("#grant-origin").checked) {
      if(!cachedOrigin) throw new Error("No ordinary active tab is cached; close and reopen this popup, then retry");
      if (!originGranted) {
        // The prompt usually closes this popup, so the background page attaches
        // once the permission is granted. Neither call may be awaited before the
        // request: Firefox only allows it directly from the click.
        const intent=browser.runtime.sendMessage({kind:"ui_attach_after_grant",tabId:cachedTabId,origin:cachedOrigin});
        const granted=await browser.permissions.request({origins:[`${cachedOrigin}/*`]});
        await intent;
        if (!granted) { await send({kind:"ui_cancel_attach"}); throw new Error("Origin permission was not granted"); }
        originGranted=true;
        render({...await browser.runtime.sendMessage({kind:"ui_status"}),attaching:true});
        return;
      }
    }
    await send({kind:"ui_attach"});
  } catch (caught) { error.textContent=caught.message || String(caught); }
});
document.querySelector("#detach").addEventListener("click", () => { wasAwaiting = false; send({kind:"ui_detach"}); });
const settings = await browser.storage.local.get(["baseUrl"]); document.querySelector("#base-url").value = settings.baseUrl || "http://localhost:4000";
// A prompt that was denied after it closed the popup left its attach waiting.
send({kind:"ui_cancel_attach"});
const [activeTab]=await browser.tabs.query({active:true,currentWindow:true}); if(activeTab && /^https?:/.test(activeTab.url)) { const origin=new URL(activeTab.url).origin; originGranted=await browser.permissions.contains({origins:[`${origin}/*`]}); cachedTabId=activeTab.id; cachedOrigin=origin; }
