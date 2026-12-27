import {fault, opaqueId} from "./protocol.js";
import {restrictedUrl} from "./snapshot.js";

export class FirefoxExecutor {
  constructor(api = browser) { this.api = api; this.attachment = null; this.attachProposal = null; this.navigation=null; this.navigationEpoch=0; }

  async proposeUserSelectedTab() {
    const [tab] = await this.api.tabs.query({active: true, currentWindow: true});
    if (!tab || restrictedUrl(tab.url)) throw fault("restricted", {target_class: "restricted_page"});
    const url = new URL(tab.url);
    this.attachProposal = {id:opaqueId("attach-proposal"),tabId:tab.id,tabNonce:opaqueId("tab-instance"),documentId:opaqueId("document"),proposedAt:Date.now(),expiresAt:Date.now()+120000,url:tab.url};
    return {event:"attach_proposed",attach_proposal_id:this.attachProposal.id,url:tab.url,title:String(tab.title || "").slice(0,512),target:{origin:url.origin,access:"active_tab"}};
  }

  async execute(operation, params, context) {
    return withDeadline((async()=>{
      if (operation === "browser_status") return this.status(context.connected);
      if (operation === "browser_attach") return this.attach(params);
      if (operation === "browser_detach") return this.detach(params);
      if (operation === "browser_navigate") return this.navigate(params, context.deadline);
      if (operation === "browser_snapshot") return this.snapshot(params);
      if (operation === "browser_screenshot") return this.screenshot(params, context.transport);
      throw fault("unsupported_operation");
    })(), context.deadline);
  }

  status(connected) {
    const result = {connection_status: connected ? "connected" : "disconnected", attached: Boolean(this.attachment)};
    if (this.attachment) Object.assign(result, {attachment_id: this.attachment.id, document_id: this.attachment.documentId});
    return result;
  }

  async attach({user_gesture: gesture, attach_proposal_id: proposalId}) {
    const proposal = this.attachProposal;
    if (gesture !== true || !proposal || proposal.id !== proposalId) throw fault("stale", {identity:"attach_proposal"});
    if (proposal.expiresAt < Date.now()) { this.attachProposal=null; throw fault("stale", {identity:"attach_proposal"}); }
    const tab = await this.tabOrClosed(proposal.tabId);
    if (this.attachProposal !== proposal) throw fault("stale", {identity:"attach_proposal"});
    if (tab.url !== proposal.url) { this.attachProposal=null; throw fault("target_replaced"); }
    if (restrictedUrl(tab.url)) throw fault("restricted", {target_class: "restricted_page"});
    this.attachment = {id: opaqueId("attachment"), documentId: proposal.documentId, tabId: tab.id, tabNonce:proposal.tabNonce, url: tab.url, activeTabOrigin: new URL(tab.url).origin};
    this.attachProposal = null;
    return {attachment_id: this.attachment.id, document_id: this.attachment.documentId, attach_proposal_id:proposalId, url: tab.url, title: String(tab.title || "").slice(0, 4096)};
  }

  detach(params) { this.assertAttachment(params); const id = this.attachment.id; this.attachment = null; return {attachment_id: id, detached: true}; }

  async navigate(params, deadline) {
    this.assertDocument(params);
    if (restrictedUrl(params.url)) throw fault("restricted", {target_class: "restricted_page"});
    const origin = `${new URL(params.url).origin}/*`;
    if (!(await this.api.permissions.contains({origins: [origin]}))) throw fault("permission_required", {origin});
    this.assertDocument(params);
    const tabId = this.attachment.tabId;
    const navigation={epoch:++this.navigationEpoch,tabId,targetUrl:params.url,newDocumentId:opaqueId("document"),rotated:false,cancelled:false};
    this.navigation=navigation;
    try { const completion = waitForTab(this.api, tabId, deadline); await this.api.tabs.update(tabId, {url: params.url}); await completion; }
    catch (error) {
      navigation.cancelled=true;
      if (error.browserHostError?.code === "timed_out") { this.invalidateTarget(tabId,"target_replaced"); throw error; }
      if (!this.attachment) throw fault(this.lastInvalidationReason || "target_replaced");
      throw error.browserHostError ? error : fault("target_replaced");
    }
    if (navigation.cancelled || this.navigation?.epoch !== navigation.epoch || !this.attachment) throw fault("outcome_unknown");
    const tab = await this.tabOrClosed(tabId);
    if (!navigation.rotated) this.rotateExpectedNavigation(navigation,tab.url);
    this.attachment.url = tab.url; this.navigation=null;
    return {attachment_id: this.attachment.id, document_id: this.attachment.documentId, url: tab.url};
  }

  observeTabUpdate(tabId,change) {
    if (this.attachment?.tabId !== tabId) return null;
    const navigation=this.navigation;
    if (navigation && navigation.tabId===tabId && !navigation.cancelled && (change.status==="loading" || change.status==="complete" || typeof change.url==="string")) {
      if (!navigation.rotated && (change.status==="loading" || typeof change.url==="string")) this.rotateExpectedNavigation(navigation,change.url || navigation.targetUrl);
      return {expected:true};
    }
    return {expected:false,prior:this.invalidateTarget(tabId,"target_replaced")};
  }

  rotateExpectedNavigation(navigation,url) { if(navigation.cancelled || this.navigation?.epoch!==navigation.epoch || !this.attachment)return; this.attachment.documentId=navigation.newDocumentId; this.attachment.url=url; navigation.rotated=true; }

  async snapshot(params) {
    this.assertDocument(params); await this.ensurePermission();
    try {
      await this.api.scripting.executeScript({target: {tabId: this.attachment.tabId}, files: ["src/content.js"]});
      const result = await this.api.tabs.sendMessage(this.attachment.tabId, {kind:"stateagent_snapshot", documentId:this.attachment.documentId, maxNodes:params.max_nodes, maxDepth:params.max_depth});
      return {attachment_id:this.attachment.id, document_id:this.attachment.documentId, ...result};
    } catch (error) { throw classifyApiError(error); }
  }

  async screenshot(params, transport) {
    try {
      this.assertDocument(params); await this.ensurePermission();
      const tab = await this.tabOrClosed(this.attachment.tabId);
      this.assertDocument(params);
      if (!tab.active) throw fault("unavailable", {requires: "visible_active_tab"});
      const dataUrl = await this.api.tabs.captureVisibleTab(tab.windowId, {format:"png"});
      const blob = await (await fetch(dataUrl)).blob();
      const dimensions = await imageDimensions(dataUrl);
      const receipt = await transport.uploadScreenshot(params.artifact_upload, blob, dimensions);
      return {attachment_id:this.attachment.id, document_id:this.attachment.documentId, artifact_receipt:receipt};
    } catch (error) { if (error?.browserHostError) throw error; console.error("stateagent screenshot failed", error); throw classifyApiError(error); }
  }

  // Forgets the target and cancels work on it.
  reset() {
    if (this.navigation) this.navigation.cancelled = true;
    this.attachment = null; this.attachProposal = null;
  }

  assertAttachment(params) { if (!this.attachment) throw fault("not_attached"); if (params.attachment_id !== this.attachment.id) throw fault("stale", {identity:"attachment"}); }
  assertDocument(params) { this.assertAttachment(params); if (params.document_id !== this.attachment.documentId) throw fault("stale", {identity:"document"}); }
  async ensurePermission() { const tab = await this.tabOrClosed(this.attachment.tabId); const tabOrigin = new URL(tab.url).origin; const origin = `${tabOrigin}/*`; if (tabOrigin !== this.attachment.activeTabOrigin && !(await this.api.permissions.contains({origins:[origin]}))) throw fault("permission_revoked", {origin}); }
  async tabOrClosed(id) { try { return await this.api.tabs.get(id); } catch (_error) { this.attachment = null; throw fault("tab_closed"); } }
  invalidateProposal(tabId = null) { if (this.attachProposal && (tabId === null || this.attachProposal.tabId === tabId)) this.attachProposal=null; }
  invalidateTarget(tabId,reason="target_replaced") { if (this.attachment?.tabId !== tabId) return null; const prior={attachment_id:this.attachment.id,document_id:this.attachment.documentId}; if(this.navigation?.tabId===tabId)this.navigation.cancelled=true; this.lastInvalidationReason=reason; this.attachment=null; return prior; }
}

export function classifyApiError(error) {
  const message = String(error?.message || error);
  if (/Missing host permission|permission/i.test(message)) return fault("permission_revoked");
  if (/NetworkError|network/i.test(message)) return fault("unavailable", {cause: "network"});
  if (/Invalid tab ID|No tab with id/i.test(message)) return fault("tab_closed");
  if (/restricted|privileged|about:/i.test(message)) return fault("restricted", {target_class:"restricted_page"});
  if (/frame/i.test(message)) return fault("frame_inaccessible");
  return fault("internal_executor_error");
}

function waitForTab(api, tabId, deadline) {
  return new Promise((resolve, reject) => {
    const remaining = Math.max(0, deadline - Date.now());
    const timer = setTimeout(() => finish(reject, fault("timed_out")), remaining);
    const updated = (id, change) => { if (id === tabId && change.status === "complete") finish(resolve); };
    const removed = id => { if (id === tabId) finish(reject, fault("tab_closed")); };
    function finish(callback, value) { clearTimeout(timer); api.tabs.onUpdated.removeListener(updated); api.tabs.onRemoved.removeListener(removed); callback(value); }
    api.tabs.onUpdated.addListener(updated); api.tabs.onRemoved.addListener(removed);
  });
}

function imageDimensions(dataUrl) { return new Promise((resolve, reject) => { const image = new Image(); image.onload = () => resolve({width:image.naturalWidth,height:image.naturalHeight}); image.onerror = reject; image.src = dataUrl; }); }
function withDeadline(promise, deadline) { const remaining = deadline - Date.now(); if (remaining <= 0) { if (remaining > -300000) return promise; return Promise.reject(fault("timed_out")); } return new Promise((resolve,reject)=>{ const timer=setTimeout(()=>reject(fault("timed_out")),remaining); promise.then(value=>{clearTimeout(timer);resolve(value);},error=>{clearTimeout(timer);reject(error);}); }); }
