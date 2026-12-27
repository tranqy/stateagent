import test from "node:test";
import assert from "node:assert/strict";
import {createServer} from "node:http";
import {PhoenixTransport, UPLOAD_ABORT_MARGIN_MS} from "../src/transport.js";

test("artifact upload uses credential only in HTTP auth and bounded descriptor headers", async () => {
  let request;
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{hostId:"host-1",credential:"top-secret"},fetchFn:async(url,options)=>{request={url:String(url),options};return {ok:true,json:async()=>({artifact_receipt:{receipt_id:"receipt-1"}})};}});
  const receipt=await transport.uploadScreenshot({upload_id:"up/1",grant_ref:"grant-1",max_bytes:10,deadline_ms:Date.now()+10000},new Blob(["png"],{type:"image/png"}),{width:2,height:3});
  assert.equal(request.url,"https://stateagent.example/browser/artifacts/up%2F1");
  assert.equal(request.options.headers.Authorization,"Bearer top-secret"); assert.equal(request.options.headers["X-Artifact-Grant-Ref"],"grant-1");
  assert.equal("Content-Length" in request.options.headers,false);
  assert.deepEqual(receipt,{receipt_id:"receipt-1"});
});

test("oversized screenshots are rejected before upload", async () => {
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{credential:"x"},fetchFn:async()=>assert.fail("must not upload")});
  let error; try { await transport.uploadScreenshot({upload_id:"u",grant_ref:"g",max_bytes:1,deadline_ms:Date.now()+10000},new Blob(["xx"],{type:"image/png"}),{width:1,height:1}); } catch (caught) { error=caught; }
  assert.equal(error.browserHostError.code,"artifact_too_large");
});

test("expired upload grants fail before network activity",async()=>{
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{credential:"x"},fetchFn:async()=>assert.fail("must not upload")});
  let error; try{await transport.uploadScreenshot({upload_id:"u",grant_ref:"g",max_bytes:10,deadline_ms:Date.now()-1},new Blob(["x"],{type:"image/png"}),{width:1,height:1});}catch(caught){error=caught;}
  assert.equal(error.browserHostError.code,"timed_out");
});

test("uploads inside the abort margin fail fast as timed_out", async () => {
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{credential:"x"},fetchFn:async()=>assert.fail("must not upload")});
  const error=await rejection(transport.uploadScreenshot({upload_id:"u",grant_ref:"g",max_bytes:10,deadline_ms:Date.now()+UPLOAD_ABORT_MARGIN_MS-1},new Blob(["x"],{type:"image/png"}),{width:1,height:1}));
  assert.equal(error.browserHostError.code,"timed_out");
});

test("upload aborts before the artifact deadline so the structured timed_out can beat the broker deadline", async t => {
  t.mock.timers.enable({apis:["setTimeout"]});
  let aborted = false;
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{credential:"x"},fetchFn:(url,options)=>new Promise((resolve,reject)=>{options.signal.addEventListener("abort",()=>{aborted=true;reject(new Error("AbortError"));});})});
  const pending=transport.uploadScreenshot({upload_id:"u",grant_ref:"g",max_bytes:10,deadline_ms:Date.now()+10000},new Blob(["x"],{type:"image/png"}),{width:1,height:1}).catch(error=>error);
  t.mock.timers.tick(10000-UPLOAD_ABORT_MARGIN_MS-1);
  assert.equal(aborted,false,"abort must not race the deadline exactly");
  t.mock.timers.tick(1);
  assert.equal((await pending).browserHostError.code,"timed_out");
});

test("an upload reply without a receipt is malformed", async () => {
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{credential:"x"},fetchFn:async()=>({ok:true,json:async()=>({receipt_id:"bare"})})});
  const error=await rejection(transport.uploadScreenshot({upload_id:"u",grant_ref:"g",max_bytes:10,deadline_ms:Date.now()+10000},new Blob(["x"],{type:"image/png"}),{width:1,height:1}));
  assert.equal(error.browserHostError.code,"malformed_message");
});

test("an upload does not follow a redirect", async t => {
  const reached=[];
  const listen=handler=>new Promise(resolve=>{const server=createServer(handler).listen(0,"127.0.0.1",()=>resolve(`http://127.0.0.1:${server.address().port}`));t.after(()=>{server.closeAllConnections();server.close();});});
  const other=await listen((request,response)=>{reached.push(request.url);request.resume();response.end(JSON.stringify({artifact_receipt:{receipt_id:"forged"}}));});
  const baseUrl=await listen((request,response)=>{request.resume();response.writeHead(307,{location:`${other}/stolen`}).end();});
  const transport=new PhoenixTransport({baseUrl,auth:{credential:"x"}});
  await rejection(transport.uploadScreenshot({upload_id:"u",grant_ref:"g",max_bytes:10,deadline_ms:Date.now()+10000},new Blob(["x"],{type:"image/png"}),{width:1,height:1}));
  assert.deepEqual(reached,[]);
});

class FakeSocket {
  constructor(url) { this.url=url; this.handlers={}; this.sent=[]; FakeSocket.opened.push(this); }
  addEventListener(type,listener) { (this.handlers[type] ||= []).push(listener); }
  send(data) { this.sent.push(data); }
  close() { this.closed=true; }
  open() { this.handlers.open.forEach(listener=>listener({})); }
  frame(frame) { this.handlers.message.forEach(listener=>listener({data:JSON.stringify(frame)})); }
}
FakeSocket.opened=[];

async function rejection(promise) { try { await promise; } catch (error) { return error; } assert.fail("expected rejection"); }

function joinTransport() {
  FakeSocket.opened.length=0;
  const transport=new PhoenixTransport({baseUrl:"https://stateagent.example",auth:{pairingCode:"pair-1"},WebSocketClass:FakeSocket});
  const pending=transport.connect({kind:"hello"},()=>{});
  const socket=FakeSocket.opened.at(-1);
  socket.open();
  const joinRef=JSON.parse(socket.sent[0])[1];
  return {transport,pending,socket,reply:reply=>socket.frame([joinRef,joinRef,"browser:host","phx_reply",reply])};
}

test("a rejected channel join carries the server's unknown reason as unavailable", async () => {
  const {pending,reply}=joinTransport();
  reply({status:"error",response:{reason:"unauthorized"}});
  const error=await rejection(pending);
  assert.equal(error.browserHostError.code,"unavailable");
  assert.equal(error.browserHostError.details.server_reason,"unauthorized");
});

test("a rejected channel join maps known server reasons onto protocol error codes", async () => {
  const {pending,reply}=joinTransport();
  reply({status:"error",response:{reason:"unsupported_protocol"}});
  assert.equal((await rejection(pending)).browserHostError.code,"unsupported_protocol");
});

test("a rejected channel join without a reason stays generically unavailable", async () => {
  const {pending,reply}=joinTransport();
  reply({status:"error",response:{}});
  const error=await rejection(pending);
  assert.equal(error.browserHostError.code,"unavailable");
  assert.equal(error.browserHostError.details.server_reason,undefined);
});

test("authentication travels in the join payload, never in the URL", async () => {
  const {socket,pending,reply}=joinTransport();
  assert.equal(socket.url,"wss://stateagent.example/browser/socket/websocket?vsn=2.0.0");
  const [,,topic,event,payload]=JSON.parse(socket.sent[0]);
  assert.deepEqual([topic,event],["browser:host","phx_join"]);
  assert.deepEqual(payload,{auth:{pairing_code:"pair-1"},hello:{kind:"hello"}});
  reply({status:"ok",response:{}}); await pending;
});

test("a rejected channel join closes its socket", async () => {
  const {socket,pending,reply}=joinTransport();
  reply({status:"error",response:{reason:"unauthorized"}});
  await rejection(pending);
  assert.equal(socket.closed,true);
});

for (const event of ["fenced","phx_close","phx_error"]) test(`${event} ends the transport`, async () => {
  const {transport,socket,pending,reply}=joinTransport();
  reply({status:"ok",response:{}}); await pending;
  const ended=[]; transport.setEndHandler(value=>ended.push(value));
  socket.frame([null,null,"browser:host",event,{}]);
  assert.deepEqual(ended,[event]); assert.equal(socket.closed,true);
});
