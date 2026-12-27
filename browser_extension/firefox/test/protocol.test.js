import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import {canonicalJson, freezeCapabilities, invalidationData, parsePhoenixFrame, RequestCache, sha256Hex, validateRequest, validateWelcome} from "../src/protocol.js";

test("canonical JSON uses explicit UTF-8 key ordering and matches contract hashes", async () => {
  const vectors = JSON.parse(fs.readFileSync(new URL("../../../priv/browser_host_fixtures/v1/hash_vectors.json", import.meta.url)));
  for (const vector of vectors) {
    assert.equal(canonicalJson(vector.value), vector.canonical, vector.name);
    assert.equal(await sha256Hex(vector.value), vector.sha256, vector.name);
  }
});

test("invalidation host events use the reason as the event name", () => {
  const prior={attachment_id:"attachment-1",document_id:"document-1"};
  for (const reason of ["tab_closed","target_replaced","permission_revoked"]) {
    assert.deepEqual(invalidationData(reason,prior),{event:reason,attachment_id:"attachment-1",document_id:"document-1"});
  }
  assert.deepEqual(invalidationData("tab_closed"),{event:"tab_closed"});
});

test("request cache replays identical requests and rejects conflicting reuse", () => {
  const cache=new RequestCache(); const response={kind:"response"}; cache.store("request-1","hash-a",response);
  assert.equal(cache.lookup("request-1","hash-a"),response);
  let error; try { cache.lookup("request-1","hash-b"); } catch (caught) { error=caught; }
  assert.equal(error.browserHostError.code,"duplicate_conflict");
});

test("capability snapshot is frozen and matches reviewed fixture hash", async () => {
  const capabilities = await freezeCapabilities({observedVersion:"142.0"});
  assert.equal(capabilities.capability_hash, "82d7bd7757c0ffd1c771190e218041f5ddf301ddfcb949fa40e5965d7f6015e0");
  assert.equal(capabilities.native_input, false);
  assert.equal(capabilities.cdp_transport, false);
});

test("parses and validates the reviewed welcome envelope fixture", () => {
  const welcome=JSON.parse(fs.readFileSync(new URL("../../../priv/browser_host_fixtures/v1/welcome.json",import.meta.url)));
  assert.deepEqual(validateWelcome(welcome,"82d7bd7757c0ffd1c771190e218041f5ddf301ddfcb949fa40e5965d7f6015e0"),{connectionGeneration:"generation-fixture-0001",sequence:1});
  assert.equal(parsePhoenixFrame(JSON.stringify(["1","1","browser:host","envelope",welcome]))[4].kind,"welcome");
  let error; try{parsePhoenixFrame("{".repeat(300000));}catch(caught){error=caught;} assert.equal(error.browserHostError.code,"malformed_message");
});

test("rejects stale generations and expired requests", () => {
  const request = {protocol_version:1,kind:"request",message_id:"message-1",sent_at:"2026-08-30T13:30:00Z",connection_generation:"old",sequence:1,body:{request_id:"request-1",operation:"browser_status",deadline_ms:200,params:{}}};
  let error; try { validateRequest(request,"new",100); } catch (caught) { error=caught; }
  assert.equal(error.browserHostError.code,"stale");
  request.connection_generation = "new";
  try { validateRequest(request,"new",200); } catch (caught) { error=caught; }
  assert.equal(error.browserHostError.code,"timed_out");
});

test("request validation rejects malformed envelope metadata and non-object params",()=>{
  const base={protocol_version:1,kind:"request",message_id:"message-1",sent_at:"2026-08-30T13:30:00Z",connection_generation:"generation-1",sequence:1,body:{request_id:"request-1",operation:"browser_status",deadline_ms:200,params:{}}};
  for(const mutate of [value=>{value.message_id="";},value=>{value.sent_at="yesterday";},value=>{value.sequence=0;},value=>{value.body.params=[];}]){
    const value=structuredClone(base); mutate(value); let error; try{validateRequest(value,"generation-1",100);}catch(caught){error=caught;} assert.equal(error.browserHostError.code,"malformed_message");
  }
});
