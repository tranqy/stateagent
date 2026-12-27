const SENSITIVE_INPUT_TYPES = new Set(["password", "email", "tel"]);
const REDACTED = "[REDACTED]";

export function semanticSnapshot(root = document, options = {}) {
  const maxNodes = clamp(options.maxNodes, 1, 1000, 1000);
  const maxDepth = clamp(options.maxDepth, 1, 24, 24);
  const documentId = String(options.documentId || "document");
  const nodes = [];
  const inaccessibleFrames = [];
  let truncated = false;
  let refSequence = 0;
  let visited = 0;
  let textBytes = 0;
  const maxVisited = Math.min(5000, maxNodes * 8);
  const maxFrames = 32;
  const maxTextBytes = 65536;
  const encoder = new TextEncoder();

  function visit(node, depth) {
    visited += 1;
    if (visited > maxVisited || depth > maxDepth || nodes.length >= maxNodes) { truncated = true; return; }
    if (node.nodeType !== 1) return;
    const element = node;
    if (element.matches?.("script,style,noscript,template,[hidden],[aria-hidden='true']")) return;
    const role = derivedRole(element);
    let name = accessibleName(element);
    const remainingText = Math.max(0,maxTextBytes-textBytes);
    name = truncateUtf8(name,Math.min(512,remainingText),encoder);
    textBytes += encoder.encode(name).length;
    if (role || name) {
      nodes.push({ref: `${documentId}:element:${++refSequence}`, role: role || "generic", name: bound(name, 512), depth, states: states(element)});
    }
    if (element.localName === "iframe" || element.localName === "frame") {
      try {
        if (element.contentDocument?.documentElement) visit(element.contentDocument.documentElement, depth + 1);
        else if (inaccessibleFrames.length < maxFrames) inaccessibleFrames.push(frameEvidence(element, "unavailable")); else truncated=true;
      } catch (_error) {
        if (inaccessibleFrames.length < maxFrames) inaccessibleFrames.push(frameEvidence(element, "cross_origin")); else truncated=true;
      }
      return;
    }
    const children = element.shadowRoot?.mode === "open" ? [...element.shadowRoot.children] : [...element.children];
    for (const child of children) {
      visit(child, depth + 1);
      if (visited >= maxVisited || nodes.length >= maxNodes) { truncated=true; break; }
    }
  }

  visit(root.documentElement || root, 0);
  const result={fidelity: "dom_aria_derived", truncated, nodes, inaccessible_frames: inaccessibleFrames};
  while (encoder.encode(JSON.stringify(result)).length > 262144 && result.nodes.length) { result.nodes.pop(); result.truncated=true; }
  return result;
}

export function accessibleName(element) {
  if (sensitiveElement(element)) return REDACTED;
  const aria = element.getAttribute?.("aria-label");
  if (aria) return redactText(aria, element);
  const labelledBy = element.getAttribute?.("aria-labelledby");
  if (labelledBy) {
    const labels = labelledBy.split(/\s+/).map(id => element.ownerDocument?.getElementById(id)?.textContent || "").join(" ").trim();
    if (labels) return redactText(labels, element);
  }
  if (["INPUT", "TEXTAREA", "SELECT"].includes(element.tagName)) {
    return redactText(element.getAttribute("placeholder") || associatedLabel(element) || "", element);
  }
  const aggregateAllowed=/^(A|BUTTON|H1|H2|H3|H4|H5|H6|LABEL|OPTION)$/.test(element.tagName) || !element.children?.length;
  return redactText(element.getAttribute?.("alt") || element.getAttribute?.("title") || (aggregateAllowed ? element.textContent?.trim() : "") || "", element);
}

export function sensitiveElement(element) {
  const type = String(element.getAttribute?.("type") || "").toLowerCase();
  const autocomplete = String(element.getAttribute?.("autocomplete") || "").toLowerCase();
  const identity = `${element.getAttribute?.("name") || ""} ${element.id || ""} ${element.getAttribute?.("aria-label") || ""}`.toLowerCase();
  return SENSITIVE_INPUT_TYPES.has(type) || /current-password|new-password|one-time-code|cc-|username/.test(autocomplete) || /password|passwd|secret|token|api.?key|credit.?card|card.?number|cvv|ssn|social.?security/.test(identity);
}

export function restrictedUrl(url) {
  try {
    const parsed = new URL(url);
    return !["http:", "https:"].includes(parsed.protocol);
  } catch (_error) { return true; }
}

function derivedRole(element) {
  const explicit = element.getAttribute?.("role");
  if (explicit) return explicit.split(/\s+/)[0];
  return ({A:"link", BUTTON:"button", H1:"heading", H2:"heading", H3:"heading", H4:"heading", H5:"heading", H6:"heading", INPUT:"textbox", TEXTAREA:"textbox", SELECT:"combobox", IMG:"img", NAV:"navigation", MAIN:"main", FORM:"form", TABLE:"table", LI:"listitem"})[element.tagName] || "";
}

function states(element) {
  const values = [];
  if (element.hasAttribute?.("disabled")) values.push("disabled");
  if (element.getAttribute?.("aria-expanded") === "true") values.push("expanded");
  if (element.getAttribute?.("aria-checked") === "true" || element.checked === true) values.push("checked");
  return values;
}

function associatedLabel(element) {
  if (!element.id) return "";
  try { return element.ownerDocument?.querySelector(`label[for="${CSS.escape(element.id)}"]`)?.textContent?.trim() || ""; }
  catch (_error) { return ""; }
}

function redactText(text, element) {
  if (sensitiveElement(element)) return REDACTED;
  return String(text).replace(/\b(?:bearer\s+)?[A-Za-z0-9_-]{24,}\b/gi, REDACTED).replace(/\b\d{12,19}\b/g, REDACTED);
}

function frameEvidence(frame, reason) {
  let origin = "opaque";
  try { origin = new URL(frame.getAttribute?.("src") || frame.src, frame.ownerDocument.location.href).origin.slice(0,512); } catch (_error) {}
  return {reason, origin};
}

function bound(value, max) { return String(value || "").replace(/\s+/g, " ").trim().slice(0, max); }
function clamp(value, min, max, fallback) { return Number.isInteger(value) ? Math.min(max, Math.max(min, value)) : fallback; }
function truncateUtf8(value,max,encoder){ let text=String(value||""); while(encoder.encode(text).length>max) text=text.slice(0,-1); return text; }
