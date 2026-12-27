import test from "node:test";
import assert from "node:assert/strict";
import {BrowserHost} from "../src/host.js";
import {PhoenixTransport} from "../src/transport.js";

const A = "https://a.example", B = "https://b.example";
console.error = () => {};
// Hashing is the only work here that leaves the event loop, so its duration
// depends on the machine. Everything is settled once no hash is running and
// several turns have passed without starting another.
let hashing = 0;
const digest = crypto.subtle.digest.bind(crypto.subtle);
crypto.subtle.digest = async (...args) => { hashing += 1; try { return await digest(...args); } finally { hashing -= 1; } };
async function settle() { for (let quiet = 0; quiet < 20; quiet = hashing ? 0 : quiet + 1) await new Promise(resolve => setImmediate(resolve)); }
async function rejection(promise) { try { await promise; } catch (error) { return error; } assert.fail("expected rejection"); }
function deferred() { let resolve; const promise = new Promise(done => { resolve = done; }); return {promise, resolve}; }

// A server that pairs any code and records what each origin was sent.
class FakeSocket {
  constructor(url, server) { this.origin = new URL(url).origin.replace(/^ws/,"http"); this.url = url; this.server = server; this.handlers = {}; this.sent = []; this.sequence = 1; server.sockets.push(this); queueMicrotask(() => this.emit("open")); }
  addEventListener(type, listener) { (this.handlers[type] ||= []).push(listener); }
  emit(type, event = {}) { (this.handlers[type] || []).forEach(listener => listener(event)); }
  frame(event, payload, ref = null) { this.emit("message", {data:JSON.stringify([null, ref, "browser:host", event, payload])}); }
  close() { if (this.closed) return; this.closed = true; queueMicrotask(() => this.emit("close")); }
  send(data) {
    const [, ref, , event, payload] = JSON.parse(data);
    if (event === "phx_join") { this.join = payload; this.server.onJoin(this, ref, payload); }
    if (event === "envelope") { this.sent.push(payload); this.frame("phx_reply", this.server.onEnvelope?.(payload) || {status:"ok",response:{}}, ref); }
  }
  welcome(ref, {auth, hello}) {
    this.generation = `generation-${this.server.sockets.length}`;
    const response = {host_id:auth.host_id || `host-of-${this.origin}`, welcome:{protocol_version:1,kind:"welcome",message_id:"welcome-1",connection_generation:this.generation,sequence:1,sent_at:new Date().toISOString(),body:{accepted_protocol_version:1,capability_hash:hello.body.capabilities.capability_hash}}};
    if (auth.pairing_code) response.credential = `credential-of-${this.origin}`;
    this.frame("phx_reply", {status:"ok",response}, ref);
  }
  request(operation, params = {}, deadline = Date.now() + 5000) {
    this.sequence += 1;
    this.frame("envelope", {protocol_version:1,kind:"request",message_id:`request-message-${this.sequence}`,connection_generation:this.generation,sequence:this.sequence,sent_at:new Date().toISOString(),body:{request_id:`request-${this.sequence}`,operation,deadline_ms:deadline,params}});
  }
}

function setup(t, stored = {}) {
  const storage = {instanceId:"instance-1", ...stored};
  const tab = {id:7,url:"https://page.example/",title:"Page",active:true,windowId:1};
  const listeners = {addListener() {},removeListener() {}};
  const api = {
    storage:{local:{get:async keys => Object.fromEntries(keys.filter(key => key in storage).map(key => [key, storage[key]])), set:async values => { Object.assign(storage, values); }, remove:async keys => { for (const key of [keys].flat()) delete storage[key]; }}},
    runtime:{getManifest:() => ({version:"1"}),getBrowserInfo:async () => ({version:"126"})},
    permissions:{getAll:async () => ({origins:[]}),contains:async () => true},
    scripting:{executeScript:async () => {}},
    tabs:{onUpdated:listeners,onRemoved:listeners,query:async () => [tab],get:async () => tab,sendMessage:async () => ({fidelity:"dom_aria_derived",truncated:false,nodes:[],inaccessible_frames:[]})}
  };
  const server = {sockets:[], onJoin:(socket, ref, payload) => socket.welcome(ref, payload)};
  class Socket extends FakeSocket { constructor(url) { super(url, server); } }
  const host = new BrowserHost({api, createTransport:options => new PhoenixTransport({...options, WebSocketClass:Socket})});
  t.after(() => host.disconnect());
  return {api, host, server, storage, tab, last:() => server.sockets.at(-1)};
}

async function pair(context, baseUrl = A) {
  await context.host.saveSettings({baseUrl, pairingCode:"code-1"});
  await context.host.connect();
  return context.last();
}

async function attach(context) {
  const socket = context.last(), proposal = await context.host.attach();
  socket.request("browser_attach", {user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  await settle();
  return socket.sent.at(-1).body.result;
}

test("pairing stores the credential with the origin that issued it", async t => {
  const context = setup(t); await pair(context);
  assert.equal(context.storage.credential, `credential-of-${A}`);
  assert.equal(context.storage.credentialOrigin, A);
  assert.equal(context.storage.pairingCode, "");
});

test("a new server URL never receives the old server's credential", async t => {
  const context = setup(t), first = await pair(context);
  await attach(context);
  await context.host.saveSettings({baseUrl:B, pairingCode:""});
  assert.match((await rejection(context.host.connect())).message, /not paired/);
  assert.equal(first.closed, true);
  assert.equal(context.server.sockets.length, 1, "nothing may contact the new server");
  assert.equal(context.host.status().attachment, null);
  assert.equal("credential" in context.storage, false);
  await context.host.saveSettings({baseUrl:B, pairingCode:"code-2"});
  await context.host.connect();
  assert.deepEqual(context.last().join.auth, {pairing_code:"code-2"});
  assert.equal(context.storage.credentialOrigin, B);
});

test("an HTTPS credential is not sent to the same host over HTTP", async t => {
  const context = setup(t); await pair(context);
  await context.host.saveSettings({baseUrl:"http://a.example", pairingCode:""});
  assert.equal((await rejection(context.host.connect())).refused, true);
  assert.equal(context.server.sockets.length, 1);
});

test("a stored credential without a matching origin is not used", async t => {
  for (const credentialOrigin of [undefined, B]) {
    const context = setup(t, {baseUrl:`${A}/`, hostId:"host-1", credential:"old", credentialOrigin});
    await context.host.start();
    assert.equal(context.server.sockets.length, 0);
    assert.match(context.host.status().notice, /not paired/);
    assert.equal(context.host.reconnectTimer, null, "retrying cannot help");
  }
});

test("switching servers mid-connect cannot store the first server's credential", async t => {
  const context = setup(t), joined = deferred();
  context.server.onJoin = (...args) => joined.resolve(args);
  await context.host.saveSettings({baseUrl:A, pairingCode:"code-1"});
  const pending = rejection(context.host.connect());
  const [socket, ref, payload] = await joined.promise;
  await context.host.saveSettings({baseUrl:B, pairingCode:"code-2"});
  socket.welcome(ref, payload);
  assert.equal((await pending).cancelled, true);
  assert.equal(context.storage.pairingCode, "code-2");
  assert.equal("credential" in context.storage, false);
});

test("connecting twice with one code keeps the credential, whichever finishes first", async t => {
  // Hold the second save at its read, then at its write, while the join is answered.
  for (const held of ["get", "set"]) {
    const context = setup(t), joined = deferred(), gate = deferred(), {local} = context.api.storage;
    context.server.onJoin = (...args) => { context.server.onJoin = (next, ...rest) => next.welcome(...rest); joined.resolve(args); };
    const settings = {baseUrl:A, pairingCode:"code-1"};
    await context.host.saveSettings(settings);
    const first = context.host.connect(), [socket, ref, payload] = await joined.promise;
    const original = local[held];
    local[held] = async value => { local[held] = original; await gate.promise; return original(value); };
    const second = context.host.saveSettings(settings).then(() => context.host.connect());
    await settle();
    socket.welcome(ref, payload); await settle();
    gate.resolve(); await Promise.all([first, second]);
    assert.equal(context.storage.credential, `credential-of-${A}`);
    assert.equal(context.storage.pairingCode, "");
    assert.equal(context.host.status().connected, true);
    assert.equal(context.server.sockets.length, 1);
  }
});

test("saving a spent code again keeps the credential, a new code replaces it", async t => {
  const context = setup(t); await pair(context); await pair(context);
  assert.equal(context.server.sockets.length, 1);
  assert.equal(context.storage.credential, `credential-of-${A}`);
  assert.equal(context.storage.pairingCode, "");
  await context.host.saveSettings({baseUrl:A, pairingCode:"code-2"}); await context.host.connect();
  assert.deepEqual(context.last().join.auth, {pairing_code:"code-2"});
});

test("a credential that arrives while another server is being saved is not stored", async t => {
  const context = setup(t), joined = deferred(), gate = deferred(), {local} = context.api.storage;
  context.server.onJoin = (...args) => joined.resolve(args);
  await context.host.saveSettings({baseUrl:A, pairingCode:"code-1"});
  const first = context.host.connect().catch(() => {}), [socket, ref, payload] = await joined.promise;
  const get = local.get;
  local.get = async keys => { local.get = get; await gate.promise; return get(keys); };
  const saved = context.host.saveSettings({baseUrl:B, pairingCode:"code-2"});
  await settle(); socket.welcome(ref, payload); await settle();
  gate.resolve(); await Promise.all([first, saved]);
  assert.equal("credential" in context.storage, false);
  assert.equal(context.storage.pairingCode, "code-2");
  assert.equal(context.host.status().connected, false);
});

test("a saved credential reconnects to the same origin, and saving again keeps the connection", async t => {
  const context = setup(t, {baseUrl:`${A}/`, hostId:"host-1", credential:"kept", credentialOrigin:A});
  await context.host.start();
  assert.deepEqual(context.last().join.auth, {host_id:"host-1",credential:"kept"});
  await context.host.saveSettings({baseUrl:A, pairingCode:""}); await context.host.connect();
  assert.equal(context.server.sockets.length, 1);
});

test("fencing disconnects, clears the attachment and does not reconnect", async t => {
  const context = setup(t), socket = await pair(context);
  await attach(context);
  socket.frame("fenced", {connection_generation:socket.generation}); socket.frame("phx_close", {});
  await settle();
  const status = context.host.status();
  assert.deepEqual([status.connected, status.attachment], [false, null]);
  assert.match(status.notice, /ended this connection/);
  assert.equal(socket.closed, true);
  assert.equal(context.host.reconnectTimer, null);
});

test("a closed or crashed channel disconnects and reconnects", async t => {
  t.mock.timers.enable({apis:["setTimeout"]});
  for (const event of ["phx_close","phx_error"]) {
    const context = setup(t), socket = await pair(context);
    socket.frame(event, {});
    assert.equal(context.host.status().connected, false);
    t.mock.timers.tick(500); await settle();
    assert.equal(context.host.status().connected, true);
    assert.equal(context.server.sockets.length, 2);
  }
});

test("a refused credential stops retrying; a transient refusal does not", async t => {
  for (const [reason, retries] of [["unauthorized", false], ["unavailable", true]]) {
    const context = setup(t, {baseUrl:`${A}/`, hostId:"host-1", credential:"kept", credentialOrigin:A});
    context.server.onJoin = (socket, ref) => socket.frame("phx_reply", {status:"error",response:{reason}}, ref);
    await context.host.start();
    assert.equal(context.last().closed, true, "a refused socket must not stay open");
    assert.equal(context.host.reconnectTimer !== null, retries);
    assert.equal(context.storage.credential, "kept");
  }
});

test("popup detach tells the server and withdraws a proposal", async t => {
  const context = setup(t), socket = await pair(context);
  // After a navigation times out, only the server still holds the tab.
  context.host.detach();
  assert.deepEqual(socket.sent.at(-1).body, {data:{event:"detached"}});
  await attach(context); context.host.detach();
  assert.deepEqual(socket.sent.at(-1).body, {data:{event:"detached"}});
  assert.equal(context.host.status().attachment, null);
  await context.host.attach(); context.host.detach();
  assert.deepEqual(socket.sent.at(-1).body, {data:{event:"detached"}});
  assert.deepEqual(socket.sent.map(value => value.sequence), [1,2,3,4,5,6]);
});

test("detaching while an attach is running leaves nothing attached", async t => {
  const context = setup(t), socket = await pair(context), gate = deferred();
  const proposal = await context.host.attach(), tab = await context.api.tabs.get();
  context.api.tabs.get = () => gate.promise;
  socket.request("browser_attach", {user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  await settle(); context.host.detach(); gate.resolve(tab); await settle();
  assert.equal(context.host.status().attachment, null);
  assert.equal(socket.sent.at(-1).body.error.code, "stale");
});

test("work from an old connection cannot answer on the new one", async t => {
  const context = setup(t), first = await pair(context), gate = deferred();
  const target = await attach(context), answer = await context.api.tabs.sendMessage();
  context.api.tabs.sendMessage = () => gate.promise;
  first.request("browser_snapshot", {attachment_id:target.attachment_id,document_id:target.document_id});
  await settle();
  const before = first.sent.length;
  await context.host.permissionsChanged();
  const second = context.last();
  assert.notEqual(second, first);
  assert.equal(context.host.status().attachment, null, "the server starts the new connection unattached");
  gate.resolve(answer); await settle();
  assert.deepEqual([first.sent.length, second.sent.length], [before, 0]);
  second.request("browser_status"); await settle();
  assert.equal(second.sent.at(-1).sequence, 1);
  assert.equal(second.sent.at(-1).connection_generation, second.generation);
});

test("an expired request is answered and does not break later ones", async t => {
  const context = setup(t), socket = await pair(context);
  socket.request("browser_status", {}, Date.now() - 1); await settle();
  assert.equal(socket.sent.at(-1).body.error.code, "timed_out");
  socket.request("browser_status"); await settle();
  assert.equal(socket.sent.at(-1).body.result.connection_status, "connected");
});

test("an envelope the server could not record starts a new connection", async t => {
  t.mock.timers.enable({apis:["setTimeout"]});
  const context = setup(t), socket = await pair(context);
  context.server.onEnvelope = () => ({status:"error",response:{code:"unavailable"}});
  socket.request("browser_status"); await settle();
  assert.equal(context.host.status().connected, false);
  context.server.onEnvelope = null; t.mock.timers.tick(500); await settle();
  assert.equal(context.host.status().connected, true);
});

test("an attach the server gave up on is released on both sides", async t => {
  const context = setup(t), socket = await pair(context);
  context.server.onEnvelope = value => value.kind === "response" ? {status:"error",response:{code:"stale"}} : null;
  await attach(context).catch(() => {});
  assert.equal(context.host.status().attachment, null);
  assert.equal(context.host.status().connected, true);
  assert.deepEqual(socket.sent.at(-1).body, {data:{event:"detached"}});
});

test("disconnecting while connecting stays disconnected", async t => {
  const context = setup(t, {baseUrl:`${A}/`, hostId:"host-1", credential:"kept", credentialOrigin:A});
  context.server.onJoin = () => {};
  const started = context.host.start(); await settle();
  context.host.disconnect(); await started;
  assert.deepEqual([context.host.status().connected, context.host.status().connecting, context.host.reconnectTimer], [false, false, null]);
});

const PAGE = "https://page.example";
const proposals = socket => socket.sent.filter(message => message.body.data?.event === "attach_proposed");

test("a new grant attaches the tab the user asked for, on the new connection", async t => {
  const context = setup(t), first = await pair(context);
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  const second = context.last();
  assert.notEqual(second, first);
  assert.deepEqual([proposals(first).length, proposals(second).length], [0, 1]);
  assert.equal(context.host.status().awaiting, true);
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(proposals(context.last()).length, 0, "one press attaches once");
});

test("a grant attaches nothing for another origin, a cancelled press or a changed tab", async t => {
  const context = setup(t); await pair(context);
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  await context.host.permissionsAdded({origins:[`${B}/*`]});
  assert.equal(proposals(context.last()).length, 0);
  context.host.cancelAttachAfterGrant();
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(proposals(context.last()).length, 0);
  context.host.attachAfterGrant({tabId:7,origin:B});
  await context.host.permissionsAdded({origins:[`${B}/*`]});
  assert.equal(proposals(context.last()).length, 0);
  const status = context.host.status();
  assert.deepEqual([status.awaiting, status.attaching], [false, false]);
  assert.match(status.notice, /Press Attach again/);
});

test("status reports a proposal until it is accepted or the server has dropped it", async t => {
  const context = setup(t); await pair(context);
  await context.host.attach();
  assert.equal(context.host.status().awaiting, true);
  context.host.connection.executor.attachProposal.proposedAt -= 30000;
  assert.equal(context.host.status().awaiting, false);
  await attach(context);
  const status = context.host.status();
  assert.equal(status.awaiting, false);
  assert.equal(status.attachment.url, `${PAGE}/`);
});

test("a grant does not attach another tab of the same site", async t => {
  const context = setup(t); await pair(context);
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  context.api.tabs.query = async () => [{...context.tab,id:99,url:`${PAGE}/other`}];
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(proposals(context.last()).length, 0);
  assert.equal(context.host.status().awaiting, false);
});

test("Detach cancels an attach that waits for a grant or a reconnect", async t => {
  const context = setup(t); await pair(context);
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  context.host.detach();
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(proposals(context.last()).length, 0);
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  const reconnecting = context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(context.host.status().attaching, true);
  context.host.detach(); await reconnecting;
  assert.equal(proposals(context.last()).length, 0);
  assert.equal(context.host.status().notice, null);
});

test("an expired attach is not made, and a failed one keeps the host's own reason", async t => {
  const context = setup(t); await pair(context);
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  context.host.attachIntent.expiresAt = Date.now() - 1;
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(proposals(context.last()).length, 0);
  context.host.fenced(context.host.connection);
  const reason = context.host.status().notice;
  context.host.attachAfterGrant({tabId:7,origin:PAGE});
  await context.host.permissionsAdded({origins:[`${PAGE}/*`]});
  assert.equal(context.host.status().notice, reason);
  assert.match(reason, /server ended/);
});
