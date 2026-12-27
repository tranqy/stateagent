import test from "node:test";
import assert from "node:assert/strict";
import {dispatchInbound} from "../src/inbound.js";

function settle() { return new Promise(resolve => setImmediate(resolve)); }

test("a hung envelope does not starve subsequent envelopes", async () => {
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const processed = [];
  const dispatch = dispatchInbound(async message => { if (message.hang) await gate; processed.push(message.id); });
  dispatch({hang:true, id:"hung"});
  dispatch({id:"later"});
  assert.deepEqual(processed, ["later"], "later envelope must be processed while the first is still hung");
  release();
  await settle();
  assert.deepEqual(processed, ["later", "hung"]);
});

test("a rejected envelope is routed to onError instead of becoming unhandled", async () => {
  const errors = [];
  const dispatch = dispatchInbound(async () => { throw new Error("boom"); }, error => errors.push(error));
  dispatch({});
  await settle();
  assert.equal(errors.length, 1);
  assert.equal(errors[0].message, "boom");
});
