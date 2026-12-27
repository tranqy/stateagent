import test from "node:test";
import assert from "node:assert/strict";
import {accessibleName, restrictedUrl, semanticSnapshot} from "../src/snapshot.js";

function element(tagName, attrs = {}, children = [], text = "") {
  const value = {nodeType:1,tagName,localName:tagName.toLowerCase(),children,textContent:text,checked:false,
    matches(selector){ return selector.includes("[hidden]") && attrs.hidden === ""; },
    getAttribute(name){ return attrs[name] ?? null; }, hasAttribute(name){ return name in attrs; }};
  for (const child of children) child.ownerDocument = value.ownerDocument;
  return value;
}

test("bounds node count and generates document-scoped opaque references", () => {
  const children = Array.from({length:5},(_,i)=>element("BUTTON",{},[],`Button ${i}`));
  const root = element("HTML",{},children); const result = semanticSnapshot({documentElement:root},{documentId:"document-a",maxNodes:2,maxDepth:24});
  assert.equal(result.nodes.length,2); assert.equal(result.truncated,true);
  assert.deepEqual(result.nodes.map(node=>node.ref),["document-a:element:1","document-a:element:2"]);
});

test("redacts sensitive input names and token-like text", () => {
  assert.equal(accessibleName(element("INPUT",{type:"password","aria-label":"Actual secret"})),"[REDACTED]");
  assert.equal(accessibleName(element("P",{},[],"Token abcdefghijklmnopqrstuvwxyz1234")),"Token [REDACTED]");
});

test("represents inaccessible frames without failing the snapshot", () => {
  const frame = element("IFRAME",{src:"https://frames.example/x"});
  Object.defineProperty(frame,"contentDocument",{get(){ throw new Error("cross origin"); }});
  const root = element("HTML",{},[frame]);
  frame.ownerDocument = {location:{href:"https://example.com"}};
  const result = semanticSnapshot({documentElement:root},{documentId:"document-a"});
  assert.deepEqual(result.inaccessible_frames,[{reason:"cross_origin",origin:"https://frames.example"}]);
});

test("classifies Firefox privileged and extension targets as restricted", () => {
  for (const url of ["about:config","moz-extension://id/page.html","file:///tmp/a"]) assert.equal(restrictedUrl(url),true);
  assert.equal(restrictedUrl("https://example.com"),false);
});

test("bounds traversal work and avoids aggregate container text",()=>{
  const children=Array.from({length:6000},()=>element("DIV",{},[],""));
  const root=element("HTML",{},children,"private aggregate text");
  const result=semanticSnapshot({documentElement:root},{documentId:"document-a",maxNodes:1000,maxDepth:24});
  assert.equal(result.truncated,true);
  assert.equal(result.nodes.some(node=>node.name.includes("private aggregate")),false);
  assert.ok(new TextEncoder().encode(JSON.stringify(result)).length<=262144);
});
