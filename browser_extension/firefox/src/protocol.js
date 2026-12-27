export const PROTOCOL_VERSION = 1;
export const MAX_SAFE_SEQUENCE = Number.MAX_SAFE_INTEGER;
export const OPERATIONS = new Set([
  "browser_status", "browser_attach", "browser_detach", "browser_navigate",
  "browser_snapshot", "browser_screenshot"
]);
export const ERROR_CODES = new Set([
  "unavailable", "disconnected", "restricted", "stale", "timed_out", "not_attached",
  "permission_required", "permission_revoked", "tab_closed", "target_replaced",
  "frame_inaccessible", "malformed_message", "unsupported_protocol", "unsupported_operation",
  "duplicate_conflict", "outcome_unknown", "artifact_too_large", "internal_executor_error",
  "invalid_deadline", "proposal_expired", "missing_grant", "malformed_params"
]);

const encoder = new TextEncoder();

export function canonicalJson(value) {
  if (value === null || typeof value === "boolean" || typeof value === "string") return JSON.stringify(value);
  if (typeof value === "number") {
    if (!Number.isFinite(value)) throw new TypeError("non-finite JSON number");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
  if (value && typeof value === "object") {
    return `{${Object.keys(value).sort(compareUtf8).map(key => `${JSON.stringify(key)}:${canonicalJson(value[key])}`).join(",")}}`;
  }
  throw new TypeError("unsupported JSON value");
}

function compareUtf8(left, right) {
  const a = encoder.encode(left);
  const b = encoder.encode(right);
  for (let index = 0; index < Math.min(a.length, b.length); index += 1) {
    if (a[index] !== b[index]) return a[index] - b[index];
  }
  return a.length - b.length;
}

export async function sha256Hex(value) {
  const digest = await crypto.subtle.digest("SHA-256", encoder.encode(typeof value === "string" ? value : canonicalJson(value)));
  return [...new Uint8Array(digest)].map(byte => byte.toString(16).padStart(2, "0")).join("");
}

export async function freezeCapabilities({observedVersion, effectiveOriginGrants = []}) {
  const capabilities = {
    status: "available", explicit_tab_attachment: true, navigate: true,
    semantic_snapshot: {supported: true, fidelity: "dom_aria_derived", max_nodes: 1000, max_depth: 24},
    viewport_screenshot: {supported: true, max_bytes: 5000000},
    synthetic_dom_events: false, native_input: false, internal_accessibility_tree: false,
    arbitrary_evaluation: false, cdp_transport: false, manifest_version: 2,
    background_mode: "persistent", firefox: {minimum_version: "126", observed_version: observedVersion},
    effective_origin_grants: [...effectiveOriginGrants].sort(compareUtf8)
  };
  return Object.freeze({...capabilities, capability_hash: await sha256Hex(capabilities)});
}

export function envelope(kind, body, state = {}) {
  const value = {
    protocol_version: PROTOCOL_VERSION, kind, message_id: opaqueId("msg"),
    sent_at: new Date().toISOString(), body
  };
  if (kind !== "hello") {
    value.connection_generation = state.connectionGeneration;
    value.sequence = state.nextSequence();
  }
  return value;
}

export function invalidationData(reason, prior = {}) { return {event: reason, ...prior}; }

export function validateRequest(message, currentGeneration, now = Date.now()) {
  if (!plainObject(message) || message.protocol_version !== 1 || message.kind !== "request" || !plainObject(message.body)) throw fault("malformed_message");
  if (!validOpaque(message.message_id) || !isoTimestamp(message.sent_at)) throw fault("malformed_message");
  if (!validOpaque(message.connection_generation)) throw fault("malformed_message");
  if (message.connection_generation !== currentGeneration) throw fault("stale");
  if (!Number.isSafeInteger(message.sequence) || message.sequence <= 0) throw fault("malformed_message");
  const {request_id: requestId, operation, deadline_ms: deadline, params} = message.body;
  if (!validOpaque(requestId) || !OPERATIONS.has(operation) || !plainObject(params)) throw fault("malformed_message");
  if (!Number.isSafeInteger(deadline)) throw fault("malformed_message");
  if (deadline <= now) throw fault("timed_out");
  return {requestId, operation, deadline, params};
}

export function validateWelcome(message, expectedCapabilityHash) {
  if (!plainObject(message) || message.protocol_version !== 1 || message.kind !== "welcome" || !validOpaque(message.message_id) || !isoTimestamp(message.sent_at) || !validOpaque(message.connection_generation) || !Number.isSafeInteger(message.sequence) || message.sequence <= 0 || !plainObject(message.body)) throw fault("malformed_message");
  if (message.body.accepted_protocol_version !== 1) throw fault("unsupported_protocol");
  if (message.body.capability_hash !== expectedCapabilityHash) throw fault("stale", {identity:"capability_snapshot"});
  return {connectionGeneration:message.connection_generation, sequence:message.sequence};
}

export function parsePhoenixFrame(raw, maxBytes = 262144) {
  if (typeof raw !== "string" || encoder.encode(raw).length > maxBytes) throw fault("malformed_message");
  let frame; try { frame=JSON.parse(raw); } catch (_error) { throw fault("malformed_message"); }
  if (!Array.isArray(frame) || frame.length !== 5 || typeof frame[2] !== "string" || typeof frame[3] !== "string" || !frame[4] || typeof frame[4] !== "object") throw fault("malformed_message");
  return frame;
}

export function plainObject(value) { return Boolean(value) && typeof value === "object" && !Array.isArray(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null); }
function isoTimestamp(value) { return typeof value === "string" && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$/.test(value) && Number.isFinite(Date.parse(value)); }

export function structuredError(code, details = {}) {
  const safeCode = ERROR_CODES.has(code) ? code : "internal_executor_error";
  return {code: safeCode, message: errorMessage(safeCode), details: redactObject(details)};
}

export function fault(code, details = {}) {
  return Object.assign(new Error(errorMessage(code)), {browserHostError: structuredError(code, details)});
}

export function opaqueId(prefix) {
  return `${prefix}-${crypto.randomUUID()}`;
}

export function validOpaque(value) {
  return typeof value === "string" && encoder.encode(value).length > 0 && encoder.encode(value).length <= 128;
}

export function redactObject(value) {
  if (Array.isArray(value)) return value.map(redactObject);
  if (!value || typeof value !== "object") return value;
  return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, sensitiveKey(key) ? "[REDACTED]" : redactObject(item)]));
}

export function sensitiveKey(key) {
  const tokens = String(key).replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);
  const compact = tokens.join("");
  const sensitive = ["authentication", "authorization", "bearer", "cookie", "credential", "credentials", "password", "passwd", "private", "secret", "token"];
  return tokens.some(token => sensitive.includes(token)) || ["apikey", "pairingcode", "privatekey"].some(token => compact.startsWith(token) || compact.endsWith(token));
}

export class RequestCache {
  constructor(limit = 256) { this.limit = limit; this.entries = new Map(); }
  lookup(requestId, hash) {
    const entry = this.entries.get(requestId);
    if (!entry) return null;
    if (entry.hash !== hash) throw fault("duplicate_conflict");
    return entry.response;
  }
  store(requestId, hash, response) {
    this.entries.set(requestId, {hash, response});
    if (this.entries.size > this.limit) this.entries.delete(this.entries.keys().next().value);
  }
  clear() { this.entries.clear(); }
}

function errorMessage(code) {
  return ({unavailable:"Browser host is unavailable", disconnected:"Browser host is disconnected", restricted:"Firefox does not expose this target", stale:"Target identity is stale", timed_out:"Browser request timed out", not_attached:"No tab is attached", permission_required:"Origin permission is required", permission_revoked:"Origin permission was revoked", tab_closed:"Attached tab was closed", target_replaced:"The attached document was replaced", frame_inaccessible:"A frame is inaccessible", malformed_message:"Malformed browser-host message", unsupported_protocol:"Unsupported browser-host protocol", unsupported_operation:"Unsupported browser operation", duplicate_conflict:"Request ID was reused with different content", outcome_unknown:"Request outcome is unknown", artifact_too_large:"Screenshot exceeds its upload grant", internal_executor_error:"Browser executor failed"})[code] || "Browser executor failed";
}
