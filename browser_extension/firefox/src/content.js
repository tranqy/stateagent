(function () {
  if (globalThis.__stateagentSnapshotInstalled) return;
  globalThis.__stateagentSnapshotInstalled = true;
  const REDACTED = "[REDACTED]";
  function sensitive(element) {
    const data = `${element.type || ""} ${element.name || ""} ${element.id || ""} ${element.autocomplete || ""} ${element.getAttribute?.("aria-label") || ""}`.toLowerCase();
    return /password|passwd|secret|token|api.?key|one-time-code|cc-|credit.?card|card.?number|cvv|ssn|social.?security/.test(data);
  }
  function name(element) {
    if (sensitive(element)) return REDACTED;
    let text = element.getAttribute("aria-label") || element.getAttribute("alt") || element.getAttribute("title") || "";
    const ids = element.getAttribute("aria-labelledby");
    if (!text && ids) text = ids.split(/\s+/).map(id => document.getElementById(id)?.textContent || "").join(" ");
    if (!text && /^(INPUT|TEXTAREA|SELECT)$/.test(element.tagName)) text = element.getAttribute("placeholder") || "";
    if (!text && (/^(A|BUTTON|H1|H2|H3|H4|H5|H6|LABEL|OPTION)$/.test(element.tagName) || !element.children.length)) text = element.textContent || "";
    return text.replace(/\s+/g, " ").trim().replace(/\b(?:bearer\s+)?[A-Za-z0-9_-]{24,}\b/gi, REDACTED).replace(/\b\d{12,19}\b/g, REDACTED).slice(0, 512);
  }
  function role(element) {
    return element.getAttribute("role")?.split(/\s+/)[0] || ({A:"link",BUTTON:"button",H1:"heading",H2:"heading",H3:"heading",H4:"heading",H5:"heading",H6:"heading",INPUT:"textbox",TEXTAREA:"textbox",SELECT:"combobox",IMG:"img",NAV:"navigation",MAIN:"main",FORM:"form",TABLE:"table",LI:"listitem"})[element.tagName] || "";
  }
  function snapshot({documentId, maxNodes = 1000, maxDepth = 24}) {
    maxNodes = Math.max(1, Math.min(1000, maxNodes)); maxDepth = Math.max(1, Math.min(24, maxDepth));
    const nodes = [], inaccessible_frames = []; let sequence = 0, truncated = false, visited=0, textBytes=0;
    const encoder=new TextEncoder(), maxVisited=Math.min(5000,maxNodes*8), maxFrames=32, maxTextBytes=65536;
    function visit(element, depth) {
      visited+=1; if (visited>maxVisited || depth > maxDepth || nodes.length >= maxNodes) { truncated = true; return; }
      if (!element || element.nodeType !== 1 || element.matches("script,style,noscript,template,[hidden],[aria-hidden='true']")) return;
      const elementRole = role(element); let elementName = name(element); while(encoder.encode(elementName).length>Math.min(512,Math.max(0,maxTextBytes-textBytes))) elementName=elementName.slice(0,-1); textBytes+=encoder.encode(elementName).length;
      if (elementRole || elementName) nodes.push({ref:`${documentId}:element:${++sequence}`, role:elementRole || "generic", name:elementName, depth, states:[element.disabled && "disabled", element.checked && "checked", element.getAttribute("aria-expanded") === "true" && "expanded"].filter(Boolean)});
      if (/^(IFRAME|FRAME)$/.test(element.tagName)) {
        try { element.contentDocument?.documentElement ? visit(element.contentDocument.documentElement, depth + 1) : inaccessible_frames.length<maxFrames ? inaccessible_frames.push({reason:"unavailable", origin:"opaque"}) : truncated=true; }
        catch (_error) { let origin = "opaque"; try { origin = new URL(element.src, location.href).origin; } catch (_) {} if(inaccessible_frames.length<maxFrames) inaccessible_frames.push({reason:"cross_origin", origin}); else truncated=true; }
        return;
      }
      const children = element.shadowRoot?.mode === "open" ? element.shadowRoot.children : element.children;
      for (const child of children) { visit(child, depth + 1); if (visited>=maxVisited || nodes.length >= maxNodes) {truncated=true;break;} }
    }
    visit(document.documentElement, 0);
    const result={fidelity:"dom_aria_derived", truncated, nodes, inaccessible_frames}; while(encoder.encode(JSON.stringify(result)).length>262144 && result.nodes.length){result.nodes.pop();result.truncated=true;} return result;
  }
  browser.runtime.onMessage.addListener(message => {
    if (message?.kind === "stateagent_snapshot") return Promise.resolve(snapshot(message));
  });
})();
