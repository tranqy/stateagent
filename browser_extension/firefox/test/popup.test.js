import test from "node:test";
import assert from "node:assert/strict";

// popup.js runs on load, so the page it needs has to exist before the import.
const elements = {};
function element(selector) { return elements[selector] ||= {value:"", textContent:"", disabled:false, listeners:{}, addEventListener(type, listener) { this.listeners[type] = listener; }}; }
globalThis.document = {querySelector:element};
let ask = async () => true;
let answer = async () => ({connected:false});
globalThis.browser = {
  runtime:{sendMessage:message => answer(message)},
  permissions:{request:origins => ask(origins),contains:async () => false},
  storage:{local:{get:async () => ({baseUrl:"https://a.example"})}},
  tabs:{query:async () => [{id:7,url:"https://page.example/path"}]}
};
await import("../popup/popup.js");

const code = element("#pairing-code"), button = element("#connect");
const submit = () => element("#connection-form").listeners.submit({preventDefault() {}});

test("Connect is disabled while connecting, and a used code is cleared", async () => {
  let finish; answer = () => new Promise(resolve => { finish = resolve; });
  code.value = "code-1";
  const submitted = submit();
  assert.equal(button.disabled, true);
  await new Promise(resolve => setImmediate(resolve));
  finish({connected:true}); await submitted;
  assert.equal(button.disabled, false);
  assert.equal(code.value, "");
});

test("a failed connection keeps the code and enables Connect again", async () => {
  answer = async () => { throw new Error("no server"); };
  code.value = "code-2"; await submit();
  assert.equal(button.disabled, false);
  assert.equal(code.value, "code-2");
  assert.equal(element("#error").textContent, "no server");
});

const press = () => element("#attach").listeners.click();
const target = element("#target");

test("the attach is left with the background page before the prompt opens", async () => {
  const calls = []; element("#grant-origin").checked = true;
  answer = async message => { calls.push(message.kind); return {connected:true}; };
  ask = async ({origins}) => { calls.push(origins[0]); return false; };
  await press();
  assert.deepEqual(calls, ["ui_attach_after_grant", "https://page.example/*", "ui_cancel_attach"]);
  assert.equal(element("#error").textContent, "Origin permission was not granted");
});

test("the popup shows the tab once Stateagent accepts it", async t => {
  t.mock.timers.enable({apis:["setTimeout"]});
  element("#grant-origin").checked = false;
  answer = async () => ({connected:true,awaiting:true});
  await press();
  assert.match(target.textContent, /awaiting/);
  answer = async () => ({connected:true,attachment:{url:"https://page.example/path"}});
  t.mock.timers.tick(1000); await new Promise(resolve => setImmediate(resolve));
  assert.equal(target.textContent, "https://page.example/path");
});

test("the permission is requested directly from the click, then the grant is shown", async t => {
  t.mock.timers.enable({apis:["setTimeout"]});
  element("#grant-origin").checked = true;
  let deliver, asked = false, sent;
  answer = message => { sent = message; return new Promise(resolve => { deliver = resolve; }); };
  ask = async () => { asked = true; return true; };
  const pressed = press();
  assert.equal(asked, true, "Firefox refuses a request made after an await");
  assert.deepEqual(sent, {kind:"ui_attach_after_grant",tabId:7,origin:"https://page.example"});
  answer = async () => ({connected:true});
  deliver({connected:true}); await pressed;
  assert.match(target.textContent, /Permission granted/);
  const kinds = []; ask = async () => assert.fail("already granted");
  answer = async message => { kinds.push(message.kind); return {connected:true}; };
  await press();
  assert.deepEqual(kinds, ["ui_attach"]);
});
