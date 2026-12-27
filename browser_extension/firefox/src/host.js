import {envelope, fault, freezeCapabilities, invalidationData, opaqueId, RequestCache, sha256Hex, structuredError, validateRequest, validateWelcome} from "./protocol.js";
import {FirefoxExecutor} from "./executor.js";
import {dispatchInbound} from "./inbound.js";
import {PhoenixTransport} from "./transport.js";

const NOT_PAIRED = "This server is not paired. Enter a one-time pairing code.";
const REFUSED = "The server refused this host. Enter a new one-time pairing code.";
const FENCED = "The server ended this connection. Connect again, or pair again if the host was revoked.";
// The server drops a proposal it has not accepted after this long.
const PROPOSAL_TTL = 30000;
// How long an attach waits for its permission prompt to be answered.
const GRANT_WAIT = 120000;
const CREDENTIAL_KEYS = ["hostId", "credential", "credentialOrigin"];

// Owns the one live connection. Everything that belongs to a connection
// (transport, sequences, replay cache, executor and its attachment) lives in
// one object, so work that outlives its connection has nothing newer to touch.
export class BrowserHost {
  constructor({api, createTransport = options => new PhoenixTransport(options), createExecutor = () => new FirefoxExecutor(api)}) {
    this.api = api; this.createTransport = createTransport; this.createExecutor = createExecutor;
    this.connection = null; this.attempt = null; this.capabilities = null; this.notice = null;
    this.reconnectTimer = null; this.reconnectAttempt = 0; this.capabilityWork = Promise.resolve();
    this.settingsWork = Promise.resolve(); this.spentCode = null; this.attachIntent = null; this.attaching = null;
  }

  start() { return this.connect().catch(error => this.retry(error)); }

  connect() {
    if (this.connection) return Promise.resolve();
    if (this.attempt) return this.attempt.promise;
    clearTimeout(this.reconnectTimer);
    const attempt = {cancelled:false, transport:null};
    this.attempt = attempt; this.notice = null;
    attempt.promise = this.open(attempt).catch(error => { error.cancelled = attempt.cancelled; throw error; }).finally(() => { if (this.attempt === attempt) this.attempt = null; });
    return attempt.promise;
  }

  async open(attempt) {
    const settings = await this.api.storage.local.get(["baseUrl", "pairingCode", "instanceId", ...CREDENTIAL_KEYS]);
    const origin = settings.baseUrl ? new URL(settings.baseUrl).origin : null;
    const auth = authFor(settings, origin);
    if (!auth) throw refusal(NOT_PAIRED);
    const instanceId = settings.instanceId || opaqueId("host");
    if (!settings.instanceId) await this.api.storage.local.set({instanceId});
    const capabilities = await this.capabilitySnapshot();
    if (attempt.cancelled) throw fault("disconnected");
    this.capabilities = capabilities;
    const hello = envelope("hello", {host:{name:"stateagent-firefox",version:this.api.runtime.getManifest().version,instance_id:instanceId},capabilities});
    const transport = attempt.transport = this.createTransport({baseUrl:settings.baseUrl, auth});
    const connection = {transport, executor:this.createExecutor(), generation:null, inboundSequence:0, inboundMessageId:null, outboundSequence:0, requestCache:new RequestCache()};
    transport.setCloseHandler(() => this.lost(connection));
    transport.setEndHandler(event => event === "fenced" ? this.fenced(connection) : this.lost(connection));
    transport.setRejectedHandler((code, sent) => this.rejected(connection, code, sent));
    transport.setProtocolErrorHandler(error => { if (this.connection === connection) this.send(connection, "protocol_error", {error:errorBody(error,"malformed_message")}); else transport.close(); });
    try {
      const reply = await transport.connect(hello, dispatchInbound(message => this.receive(connection, message), error => console.error("stateagent envelope handling failed", error)));
      if (attempt.cancelled) throw fault("disconnected");
      const welcome = validateWelcome(reply.welcome, capabilities.capability_hash);
      Object.assign(connection, {generation:welcome.connectionGeneration, inboundSequence:welcome.sequence, inboundMessageId:reply.welcome.message_id});
      this.connection = connection; this.reconnectAttempt = 0;
      if (reply.credential && reply.host_id) {
        transport.auth = {hostId:reply.host_id, credential:reply.credential};
        this.spentCode = settings.pairingCode;
        await this.storeCredential(reply, origin, settings.pairingCode);
      }
    } catch (error) {
      transport.close();
      if (this.connection === connection) this.drop();
      throw error?.browserHostError?.details?.server_reason === "unauthorized" ? refusal(REFUSED) : error;
    }
  }

  // Ends the current connection or attempt without scheduling another.
  drop() {
    clearTimeout(this.reconnectTimer);
    const {attempt, connection} = this;
    this.attempt = null; this.connection = null;
    if (attempt) { attempt.cancelled = true; attempt.transport?.close(); }
    if (connection) { connection.executor.reset(); connection.transport.close(); }
  }

  disconnect() { this.drop(); this.notice = null; }

  lost(connection) {
    if (this.connection !== connection) return;
    this.drop(); this.scheduleReconnect();
  }

  // Revoked, or replaced by another connection with the same credential.
  // Reconnecting by itself would fail in one case and start a tug-of-war in the other.
  fenced(connection) {
    if (this.connection !== connection) return;
    this.drop(); this.notice = FENCED;
  }

  retry(error) {
    if (error.cancelled) return;
    if (error.refused) this.notice = error.message;
    else this.scheduleReconnect();
  }

  scheduleReconnect() {
    clearTimeout(this.reconnectTimer);
    const delay = Math.min(30000, 500 * (2 ** this.reconnectAttempt++));
    this.reconnectTimer = setTimeout(() => this.start(), delay);
  }

  // Settings are read, compared and written in steps, so these run one at a time.
  exclusively(work) {
    const result = this.settingsWork.then(work);
    this.settingsWork = result.catch(() => {});
    return result;
  }

  storeCredential(reply, origin, pairingCode) {
    return this.exclusively(async () => {
      // The user may have saved another server or a new code since the join.
      const stored = await this.api.storage.local.get(["baseUrl", "pairingCode"]);
      if (new URL(stored.baseUrl).origin !== origin || (stored.pairingCode && stored.pairingCode !== pairingCode)) return;
      // The credential is only ever sent back to the origin that issued it.
      await this.api.storage.local.set({hostId:reply.host_id, credential:reply.credential, credentialOrigin:origin, pairingCode:""});
    });
  }

  saveSettings(settings) { return this.exclusively(() => this.writeSettings(settings)); }

  async writeSettings(settings) {
    const baseUrl = new URL(settings.baseUrl);
    if (!["http:","https:"].includes(baseUrl.protocol)) throw fault("malformed_message");
    let pairingCode = String(settings.pairingCode || "").trim();
    const stored = await this.api.storage.local.get(["baseUrl", "pairingCode"]);
    const sameServer = Boolean(stored.baseUrl) && new URL(stored.baseUrl).origin === baseUrl.origin;
    // Connect pressed again: this code already bought the current credential.
    if (sameServer && pairingCode === this.spentCode) pairingCode = "";
    const newCode = pairingCode && pairingCode !== stored.pairingCode;
    if (!sameServer || newCode) {
      this.drop(); this.spentCode = null;
      await this.api.storage.local.remove(CREDENTIAL_KEYS);
    }
    await this.api.storage.local.set({baseUrl:baseUrl.toString(), pairingCode});
  }

  // Firefox closes the popup when it shows a permission prompt, so the popup
  // can't attach afterwards. It leaves the attach here before it asks.
  attachAfterGrant({tabId, origin}) { this.attachIntent = {tabId, origin, pattern:`${origin}/*`, expiresAt:Date.now() + GRANT_WAIT}; }
  cancelAttachAfterGrant() { this.attachIntent = null; }

  async permissionsAdded({origins = []} = {}) {
    const intent = this.attachIntent;
    if (!intent || !origins.includes(intent.pattern) || intent.expiresAt < Date.now()) { await this.permissionsChanged(); return; }
    this.attachIntent = null; this.attaching = intent;
    // A new grant reconnects, which would drop a proposal made before it.
    try { await this.permissionsChanged(); await this.proposeTab(intent); }
    // A reason the host already gave, such as a revoked pairing, is more useful.
    catch (_error) { if (this.attaching === intent) this.notice ||= "The tab was not attached. Press Attach again."; }
    finally { if (this.attaching === intent) this.attaching = null; }
  }

  permissionsChanged() { this.capabilityWork = this.reconnectCapabilities(); return this.capabilityWork; }
  async reconnectCapabilities() { if (!this.connection) return; this.drop(); await this.start(); }
  async capabilitySnapshot() {
    const info = await this.api.runtime.getBrowserInfo(), permissions = await this.api.permissions.getAll();
    return freezeCapabilities({observedVersion:info.version, effectiveOriginGrants:permissions.origins || []});
  }

  attach() { this.attachIntent = null; this.attaching = null; return this.proposeTab(); }

  // With an intent, only the tab it names: the user may have changed tabs, or
  // pressed Attach or Detach, since the permission prompt opened.
  async proposeTab(intent = null) {
    await this.capabilityWork;
    const connection = this.connection;
    if (!connection) throw fault("disconnected");
    if (intent && this.attaching !== intent) throw fault("stale", {identity:"tab"});
    const proposal = await connection.executor.proposeUserSelectedTab();
    if (this.connection !== connection) throw fault("disconnected");
    if (intent && (this.attaching !== intent || connection.executor.attachProposal?.tabId !== intent.tabId || proposal.target.origin !== intent.origin)) {
      connection.executor.invalidateProposal();
      throw fault("stale", {identity:"tab"});
    }
    this.notice = null;
    this.send(connection, "host_event", {data:proposal});
    return proposal;
  }

  // Events arrive in order and a connection holds at most one attachment, so
  // this needs no IDs. A document ID could even be wrong mid-navigation. It is
  // sent even with nothing held here: after a navigation times out, only the
  // server still holds the tab.
  detach() {
    this.attachIntent = null; this.attaching = null;
    const connection = this.connection;
    if (!connection) return;
    connection.executor.reset();
    this.send(connection, "host_event", {data:invalidationData("detached")});
  }

  tabRemoved(tabId) {
    const connection = this.connection;
    if (!connection) return;
    connection.executor.invalidateProposal(tabId);
    this.invalidated(connection, connection.executor.invalidateTarget(tabId,"tab_closed"), "tab_closed");
  }

  tabUpdated(tabId, change) {
    const connection = this.connection;
    if (!connection || !(change.url || change.status === "loading" || change.status === "complete")) return;
    const observed = connection.executor.observeTabUpdate(tabId, change);
    if (observed && !observed.expected) this.invalidated(connection, observed.prior, "target_replaced");
  }

  invalidated(connection, prior, reason) { if (prior) this.send(connection, "host_event", {data:invalidationData(reason, prior)}); }

  async receive(connection, message) {
    const current = () => this.connection === connection;
    if (!current()) return;
    let request;
    try {
      // The deadline is checked after the sequence is counted: the server
      // counted this request, so skipping an expired one would refuse all later ones.
      request = validateRequest(message, connection.generation, 0);
      const replay = message.sequence === connection.inboundSequence && message.message_id === connection.inboundMessageId;
      if (!replay && message.sequence !== connection.inboundSequence + 1) throw fault(message.sequence === connection.inboundSequence ? "duplicate_conflict" : message.sequence < connection.inboundSequence ? "stale" : "malformed_message", {sequence:message.sequence});
      if (!replay) { connection.inboundSequence = message.sequence; connection.inboundMessageId = message.message_id; }
      if (request.deadline <= Date.now()) throw fault("timed_out");
      const hash = await requestHash(request);
      if (!current()) return;
      const cached = connection.requestCache.lookup(request.requestId, hash);
      if (cached) { connection.transport.sendEnvelope(cached); return; }
      const result = await connection.executor.execute(request.operation, request.params, {connected:true, deadline:request.deadline, transport:connection.transport});
      if (current()) this.respond(connection, request, hash, {result});
    } catch (error) {
      if (!current()) return;
      console.error("stateagent executor error", error);
      if (!request) { this.send(connection, "protocol_error", {error:errorBody(error,"malformed_message")}); return; }
      const hash = await requestHash(request);
      if (current()) this.respond(connection, request, hash, {error:errorBody(error,"internal_executor_error")});
    }
  }

  respond(connection, request, hash, outcome) {
    const response = this.send(connection, "response", {request_id:request.requestId, operation:request.operation, ...outcome});
    connection.requestCache.store(request.requestId, hash, response);
  }

  send(connection, kind, body) {
    const value = envelope(kind, body, {connectionGeneration:connection.generation, nextSequence:() => ++connection.outboundSequence});
    connection.transport.sendEnvelope(value);
    return value;
  }

  rejected(connection, code, sent) {
    if (this.connection !== connection) return;
    // The server did not count the envelope or no longer knows this connection.
    if (code === "unavailable" || code === "disconnected") { this.lost(connection); return; }
    // A late attach or navigate changed the target here but not on the server.
    const {operation, result} = sent.body;
    const changedTarget = result && (operation === "browser_attach" || operation === "browser_navigate");
    if (changedTarget && connection.executor.attachment?.id === result.attachment_id) this.detach();
  }

  status() {
    const attachment = this.connection?.executor.attachment, proposal = this.connection?.executor.attachProposal;
    return {attaching:Boolean(this.attaching), awaiting:Boolean(proposal) && Date.now() - proposal.proposedAt < PROPOSAL_TTL, connected:Boolean(this.connection), connecting:Boolean(this.attempt), notice:this.notice, capabilities:this.capabilities,
      attachment:attachment ? {attachment_id:attachment.id, document_id:attachment.documentId, url:attachment.url} : null};
  }
}

function authFor(settings, origin) {
  if (!origin) return null;
  if (settings.credential && settings.hostId && settings.credentialOrigin === origin) return {hostId:settings.hostId, credential:settings.credential};
  return settings.pairingCode ? {pairingCode:settings.pairingCode} : null;
}
function refusal(message) { return Object.assign(new Error(message), {refused:true}); }
function errorBody(error, fallback) { return error?.browserHostError || structuredError(fallback); }
function requestHash(request) { return sha256Hex({operation:request.operation, deadline_ms:request.deadline, params:request.params}); }
