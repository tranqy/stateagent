import test from "node:test";
import assert from "node:assert/strict";
import {FirefoxExecutor} from "../src/executor.js";

function event() { const listeners = new Set(); return {addListener:fn=>listeners.add(fn),removeListener:fn=>listeners.delete(fn),emit:(...args)=>[...listeners].forEach(fn=>fn(...args))}; }
function fakeBrowser(tab = {id:7,url:"https://example.com/",title:"Example",active:true,windowId:1}) {
  const onUpdated=event(),onRemoved=event();
  return {permissions:{contains:async()=>true},scripting:{executeScript:async()=>{}},tabs:{onUpdated,onRemoved,query:async()=>[tab],get:async()=>tab,update:async(_id,{url})=>{tab.url=url;queueMicrotask(()=>onUpdated.emit(tab.id,{status:"complete"}));},sendMessage:async()=>({fidelity:"dom_aria_derived",truncated:false,nodes:[],inaccessible_frames:[]})}};
}
async function rejection(promise) { try { await promise; assert.fail("expected rejection"); } catch (error) { return error; } }

test("attachment requires a fresh explicit toolbar gesture", async () => {
  const executor = new FirefoxExecutor(fakeBrowser());
  assert.equal((await rejection(executor.attach({user_gesture:true,attach_proposal_id:"missing"}))).browserHostError.code,"stale");
  const proposal = await executor.proposeUserSelectedTab();
  assert.equal(executor.attachment,null,"proposal must not attach locally");
  const attached = await executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id}); assert.match(attached.attachment_id,/^attachment-/); assert.equal(attached.attach_proposal_id,proposal.attach_proposal_id);
});

test("attach proposals expose top-level url/title evidence for the server", async () => {
  const executor = new FirefoxExecutor(fakeBrowser());
  const proposal = await executor.proposeUserSelectedTab();
  assert.equal(proposal.event,"attach_proposed");
  assert.equal(proposal.url,"https://example.com/");
  assert.equal(proposal.title,"Example");
  assert.deepEqual(proposal.target,{origin:"https://example.com",access:"active_tab"});
});

test("stale or replaced attach proposals are rejected", async () => {
  const api=fakeBrowser(), executor=new FirefoxExecutor(api); const proposal=await executor.proposeUserSelectedTab();
  executor.invalidateProposal();
  assert.equal((await rejection(executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id}))).browserHostError.code,"stale");
  const replacement=await executor.proposeUserSelectedTab(); const tab=(await api.tabs.query())[0]; tab.url="https://example.com/replaced";
  assert.equal((await rejection(executor.attach({user_gesture:true,attach_proposal_id:replacement.attach_proposal_id}))).browserHostError.code,"target_replaced");
});

test("navigation replaces document identity and stale references fail", async () => {
  const api=fakeBrowser(), executor=new FirefoxExecutor(api); const proposal=await executor.proposeUserSelectedTab(); const attached=await executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  const navigated=await executor.navigate({attachment_id:attached.attachment_id,document_id:attached.document_id,url:"https://example.com/next"},Date.now()+1000);
  assert.notEqual(navigated.document_id,attached.document_id);
  const error=await rejection(executor.snapshot({attachment_id:attached.attachment_id,document_id:attached.document_id})); assert.equal(error.browserHostError.code,"stale");
});

test("tab closure and permission revocation are structured", async () => {
  const api=fakeBrowser(), executor=new FirefoxExecutor(api); const proposal=await executor.proposeUserSelectedTab(); const attached=await executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  api.tabs.get=async()=>{throw new Error("Invalid tab ID")};
  assert.equal((await rejection(executor.snapshot({attachment_id:attached.attachment_id,document_id:attached.document_id}))).browserHostError.code,"tab_closed");
  const other=fakeBrowser(); const revoked=new FirefoxExecutor(other); const proposed=await revoked.proposeUserSelectedTab(); const target=await revoked.attach({user_gesture:true,attach_proposal_id:proposed.attach_proposal_id}); other.tabs.get=async()=>({...await other.tabs.query().then(x=>x[0]),url:"https://other.example/"}); other.permissions.contains=async()=>false;
  assert.equal((await rejection(revoked.snapshot({attachment_id:target.attachment_id,document_id:target.document_id}))).browserHostError.code,"permission_revoked");
});

test("all operations honor the authoritative request deadline", async()=>{
  const executor=new FirefoxExecutor(fakeBrowser());
  const tolerated=await executor.execute("browser_status",{}, {connected:true,deadline:Date.now()-1});
  assert.ok(tolerated, "barely-stale deadlines within clock-skew tolerance proceed and let the server enforce");
  const error=await rejection(executor.execute("browser_status",{}, {connected:true,deadline:Date.now()-300001}));
  assert.equal(error.browserHostError.code,"timed_out");
});

test("document replacement invalidates durable attachment identities",async()=>{
  const executor=new FirefoxExecutor(fakeBrowser()); const proposal=await executor.proposeUserSelectedTab();
  const attached=await executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  assert.deepEqual(executor.invalidateTarget(7,"target_replaced"),{attachment_id:attached.attachment_id,document_id:attached.document_id});
  assert.equal(executor.attachment,null);
  assert.equal((await rejection(executor.snapshot({attachment_id:attached.attachment_id,document_id:attached.document_id}))).browserHostError.code,"not_attached");
});

test("programmatic loading/url/complete rotates document without clearing attachment",async()=>{
  const api=fakeBrowser(),executor=new FirefoxExecutor(api); const proposal=await executor.proposeUserSelectedTab(); const attached=await executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  api.tabs.update=async(_id,{url})=>{ const tab=(await api.tabs.query())[0]; tab.url=url; for(const change of [{status:"loading"},{url},{status:"complete"}]){executor.observeTabUpdate(tab.id,change);api.tabs.onUpdated.emit(tab.id,change);} };
  const result=await executor.navigate({attachment_id:attached.attachment_id,document_id:attached.document_id,url:"https://example.com/next"},Date.now()+1000);
  assert.ok(executor.attachment); assert.notEqual(result.document_id,attached.document_id); assert.equal(result.document_id,executor.attachment.documentId);
});

test("timed-out navigation cannot mutate state on late completion",async()=>{
  const api=fakeBrowser(),executor=new FirefoxExecutor(api); const proposal=await executor.proposeUserSelectedTab(); const attached=await executor.attach({user_gesture:true,attach_proposal_id:proposal.attach_proposal_id});
  api.tabs.update=async()=>{};
  const error=await rejection(executor.navigate({attachment_id:attached.attachment_id,document_id:attached.document_id,url:"https://example.com/slow"},Date.now()+2));
  assert.equal(error.browserHostError.code,"timed_out"); assert.equal(executor.attachment,null);
  executor.observeTabUpdate(7,{status:"complete"}); assert.equal(executor.attachment,null);
});
