'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {WindowsMv6,WindowsOps,v6,redirect,restoreUrl,validContext}=require('../src/windows-mv6.cjs');
const {WindowsMv6Desktop}=require('../src/windows-mv6-desktop.cjs');
const {dispatch,serve,call}=require('../src/control.cjs');const {Engine,SimulationTransport}=require('../src/engine.cjs');
const A='2001:db8:42::12',B='2001:db8:42::30',G='00000000-0000-4000-8000-000000000012';
function context(){return {adapter:{index:12,guid:G,alias:'WLAN',hardware:true,up:true},route4:{interfaceIndex:12,source:'192.0.2.25',prefixLength:24,nextHop:'192.0.2.1'},route6:{interfaceIndex:12,source:A,prefixLength:64,nextHop:'fe80::1'},addresses:[{ip:'fe80::1%12',preferred:true,skip:false,stable:true,prefixLength:64,prefixOrigin:'WellKnown'},{ip:A,preferred:true,skip:false,stable:true,prefixLength:64,prefixOrigin:'RouterAdvertisement'},{ip:B,preferred:true,skip:false,stable:false,prefixLength:64,prefixOrigin:'RouterAdvertisement'}]};}
async function fixture(t){
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'ustb-win-mv6-'));let now=1800000000000;
  fs.writeFileSync(path.join(root,'mv6-endpoints.json'),JSON.stringify({echoIpv6:'2001:db8:100::1',portalIpv6:'2001:db8:100::2'}));
  const f={c:context(),bound:A,public:true,four:true,uid:'synthetic-only',posts:[],requests:[],afterLink:true};
  const ops={context:async()=>structuredClone(f.c),fixed:async(_scope,address,receipt)=>{fs.writeFileSync(receipt,JSON.stringify({active:true}));f.c.route6.source=address;f.c.addresses.find(x=>x.ip===address).prefixOrigin='Manual';return {source:address};},restore:async(_scope,receipt)=>{fs.writeFileSync(receipt,JSON.stringify({active:false}));return {restored:true};}};
  const fetch=async(url,o)=>{
    f.requests.push({url,o});if(o.signal?.aborted)throw new Error('Cancelled');
    if(url.includes('/drcom/chkstatus'))return {status:200,localIP:'192.0.2.25',remoteIP:'202.204.48.66',text:'dr1002('+JSON.stringify({result:1,uid:f.uid,v4ip:'198.51.100.25',v6ip:f.bound})+')'};
    if(url==='https://api6.ipify.org/'){
      if(!f.public)throw new Error('no route');return {status:200,certificateValid:true,localIP:f.c.route6.source,remoteIP:'2001:db8:100::1',text:f.c.route6.source};
    }
    if(url==='https://www.baidu.com/'){if(!f.four)throw new Error('no route');return {status:200,certificateValid:true,localIP:'192.0.2.25',remoteIP:'192.0.2.80'};}
    if(url==='http://login.ustb.edu.cn/1.htm')return {status:302,headers:{location:'http://202.204.48.82/1.htm?mv6='+encodeURIComponent(f.c.route6.source)+'&url=www.baidu.com'}};
    if(url.startsWith('http://202.204.48.82/1.htm')){f.posts.push(url);f.bound=v6(new URL(url).searchParams.get('mv6'));f.public=f.afterLink;if(f.linkError)throw new Error('unknown outcome');return {status:200};}
    throw new Error('Unexpected fixture URL');
  };
  const worker=new WindowsMv6({root,ops,fetch,now:()=>now,sleep:async()=>{}});f.worker=worker;f.ops=ops;f.tick=ms=>now+=ms;f.enable=()=>{worker.policy.enabled=true;worker.savePolicy();};f.fetch=fetch;
  t.after(()=>{worker.dispose();fs.rmSync(root,{recursive:true,force:true});});
  await worker.enroll({guid:G,confirm:true});return f;
}
test('Windows initializes disabled, returns stable candidates and never exposes session identifiers',async t=>{
  const f=await fixture(t),w=f.worker;assert.equal(w.snapshot().enabled,false);assert.equal(f.posts.length,0);
  assert.deepEqual((await w.options()).candidates,[A]);assert.equal(JSON.stringify(w.diagnostics()).includes(f.uid),false);
  assert.equal(w.snapshot().configured,true);assert.equal(w.snapshot().fresh,false);
});
test('healthy own IPv6 keeps an unrelated campus registration; stale/disconnected UI clears evidence',async t=>{
  const f=await fixture(t),w=f.worker;f.enable();f.bound='2001:db8:42::99';await w.cycle();
  assert.equal(w.snapshot().status,'OnlineSharedBinding');assert.equal(w.snapshot().ipv6Public,true);assert.equal(f.posts.length,0);
  f.tick(181000);assert.equal(w.snapshot().status,'Stale');assert.equal(w.snapshot().targetIpv6,null);
  const ui=new WindowsMv6Desktop();ui.observed({mv6:w.snapshot()},true);ui.disconnected();assert.equal(ui.snapshot().fresh,false);assert.equal(ui.snapshot().installed,false);
});
test('three failures associate once with durable hourly budget; restart and pause preserve it',async t=>{
  const f=await fixture(t),w=f.worker;f.enable();f.public=false;
  await w.cycle();f.tick(60000);await w.cycle();assert.equal(f.posts.length,0);f.tick(60000);await w.cycle();
  assert.equal(f.posts.length,1);assert.equal(w.snapshot().status,'Associated');assert.equal(w.state.associations,1);
  const disk=JSON.parse(fs.readFileSync(path.join(w.root,'state.json')));assert.equal(disk.associations,1);assert.ok(disk.lastAttempt);
  w.pause();const next=new WindowsMv6({root:path.dirname(w.root),ops:f.ops,fetch:f.fetch,now:w.now,sleep:async()=>{}});t.after(()=>next.dispose());
  assert.equal(next.policy.enabled,false);assert.equal(next.state.lastAttempt,disk.lastAttempt);next.policy.enabled=true;f.public=false;
  await next.associateOnce({confirm:true,expectedBound:f.bound,target:A});assert.equal(f.posts.length,1);assert.equal(next.snapshot().status,'AssociationCooldown');
});
test('failed external probe plus another device binding never automatically submits',async t=>{
  const f=await fixture(t);f.enable();f.public=false;f.bound='2001:db8:42::99';
  for(let n=0;n<4;n++){await f.worker.cycle();f.tick(60000);}assert.equal(f.posts.length,0);assert.equal(f.worker.state.status,'OtherDeviceBound');
});
test('one-time explicit confirmation can associate another binding, but stale consent cancels',async t=>{
  const f=await fixture(t);f.enable();f.public=false;f.bound='2001:db8:42::99';
  await assert.rejects(f.worker.associateOnce({expectedBound:f.bound,target:A}));
  await f.worker.associateOnce({confirm:true,expectedBound:'2001:db8:42::98',target:A});assert.equal(f.posts.length,0);
  await f.worker.associateOnce({confirm:true,expectedBound:f.bound,target:A});assert.equal(f.posts.length,1);
});
test('readonly probes do not consume budgets, reset failures, rebind or clear uncertain outcomes',async t=>{
  const f=await fixture(t),w=f.worker;f.enable();f.public=false;w.state.failures=2;w.state.blocked=true;const before=structuredClone(w.state);
  await w.cycle(true);assert.deepEqual(w.state,before);assert.equal(f.posts.length,0);assert.equal(w.snapshot().protected,true);
});
test('unknown association outcome is blocked across restart; a safe restore is attempted at most once',async t=>{
  const f=await fixture(t),w=f.worker;f.enable();f.public=false;f.afterLink=false;f.linkError=true;f.bound=B;
  await w.associateOnce({confirm:true,expectedBound:B,target:A});assert.equal(f.posts.length,2);assert.equal(w.state.restores,1);assert.equal(w.state.blocked,true);
  for(let n=0;n<3;n++){f.tick(3600001);await w.cycle();}assert.equal(f.posts.length,2);assert.equal(w.snapshot().status,'ManualReviewRequired');
});
test('pause cancels a pending check without a later submission or refreshed evidence',async t=>{
  const f=await fixture(t),w=f.worker;f.enable();let release,entered;const ready=new Promise(r=>entered=r);
  f.ops.context=async()=>{entered();return new Promise(r=>release=()=>r(context()));};
  const pending=w.cycle();await ready;w.pause();release();await pending;
  assert.equal(w.policy.enabled,false);assert.equal(w.snapshot().status,'Paused');assert.equal(f.posts.length,0);assert.equal(w.busy,false);
});
test('pause cancels before a failed policy write, and failed resume cannot silently enable work',async t=>{
  const f=await fixture(t),w=f.worker;const real=w.savePolicy.bind(w);w.savePolicy=()=>{throw new Error('fixture disk full');};
  assert.throws(()=>w.resume());assert.equal(w.policy.enabled,false);
  w.controller=new AbortController();const signal=w.controller.signal;w.policy.enabled=true;
  assert.throws(()=>w.pause());assert.equal(signal.aborted,true);assert.equal(w.policy.enabled,false);w.savePolicy=real;
});
test('IPv4 loss, account/network/prefix changes and virtual/tunnel adapters prevent submissions',async t=>{
  for(const change of [f=>{f.four=false;f.public=false;},f=>{f.uid='different-fixture';},f=>{f.c.route4.nextHop='192.0.2.2';},f=>{f.c.route6.source='2001:db8:43::1';},f=>{f.c.adapter.hardware=false;},f=>{f.c.route6.interfaceIndex=9;}]){
    const f=await fixture(t);f.enable();change(f);for(let n=0;n<3;n++)await f.worker.cycle();assert.equal(f.posts.length,0);assert.notEqual(f.worker.snapshot().status,'Associated');
  }
});
test('fixed mode uses only an owned stable address, preserves budgets, and supports original restore',async t=>{
  const f=await fixture(t),w=f.worker;w.state.lastAttempt=12345;w.state.associations=4;
  await assert.rejects(w.fixed({mode:'fixed',address:B,confirm:true}));
  await w.fixed({mode:'fixed',address:A,confirm:true});assert.equal(w.policy.fixedIpv6,A);assert.equal(w.state.associations,4);assert.equal(w.state.lastAttempt,12345);assert.equal(w.snapshot().fixedActive,false);
  f.enable();await w.cycle();assert.equal(w.snapshot().fixedActive,true);
  await w.fixed({mode:'auto',confirm:true});assert.equal(w.policy.addressMode,'auto');assert.equal(w.snapshot().fixedActive,false);assert.equal(w.state.lastAttempt,12345);
});
test('fixed default source mismatch prevents authentication even if fixed address is still assigned',async t=>{
  const f=await fixture(t),w=f.worker;await w.fixed({mode:'fixed',address:A,confirm:true});f.enable();f.c.route6.source=B;f.public=false;
  for(let i=0;i<3;i++)await w.cycle();assert.equal(w.snapshot().status,'FixedSourcePending');assert.equal(f.posts.length,0);
});
test('normal published mv6 redirect is strictly pinned; restoration preserves address representation',()=>{
  const url='http://202.204.48.82/1.htm?mv6=20010db8004200000000000000000012&url=a';assert.equal(redirect(url,A).u.hostname,'202.204.48.82');
  assert.equal(new URL(restoreUrl(url,A,B)).searchParams.get('mv6'),'20010db8004200000000000000000030');
  for(const bad of [url.replace('48.82','48.83'),url+'&mv6='+A,url+'&password=bad',url.replace('http:','https:'),url.replace('/1.htm','/drcom/login')])assert.throws(()=>redirect(bad,A));
  assert.throws(()=>validContext({...context(),adapter:{...context().adapter,hardware:false}}));
});
test('SYSTEM controls make password reconnect and mv6 mutually exclusive; stop pauses both',async t=>{
  const f=await fixture(t),w=f.worker;f.enable();const engine=new Engine({transport:new SimulationTransport()});t.after(()=>engine.dispose());
  for(const method of ['start','login','verifyWifi'])await assert.rejects(dispatch(engine,method,{},w),/暂停免密码/);
  const server=await serve(engine,{token:'b'.repeat(64),port:0,mv6:w});t.after(()=>{server.closeAllConnections();server.close();});const conn={token:'b'.repeat(64),port:server.address().port};
  assert.equal((await call('status',{},conn)).mv6.enabled,true);const stopped=await call('stop',{},conn);assert.equal(stopped.running,false);assert.equal(stopped.mv6.enabled,false);
  w.legacyRunning=()=>true;assert.throws(()=>w.resume(),/暂停账号密码/);
});
test('PowerShell adapter uses a fixed script and JSON stdin; native errors stay typed',async()=>{
  let received;const ops=new WindowsOps({echoIpv6:'2001:db8:100::1',ps:()=>'/fixture/powershell',run:async(...args)=>{received=args;return JSON.stringify({ok:false,status:'NetworkChanged'});}});
  await assert.rejects(ops.context({guid:G}),e=>e.status==='NetworkChanged');assert.equal(received[1].at(-2),'-File');assert.equal(JSON.parse(received[2].input).guid,G);assert.equal(JSON.parse(received[2].input).echoIpv6,'2001:db8:100::1');assert.equal(received[1].includes(G),false);
});

test('Windows uses pinned public probes without a local override and rejects invalid overrides',async t=>{
  const f=await fixture(t);
  const root=path.dirname(f.worker.root), file=path.join(root,'mv6-endpoints.json');
  fs.unlinkSync(file);
  const defaultEcho='2607:f2d8:1:3c::4',defaultPortal='2001:da8:ad:3212::3';
  let echoValid=true, echoPeer=defaultEcho;
  const fetch=async(url,options)=>{
    const response=await f.fetch(url,options);
    if(url==='https://api6.ipify.org/')return {...response,certificateValid:echoValid,remoteIP:echoPeer};
    return response;
  };
  const worker=new WindowsMv6({root,ops:f.ops,fetch,now:f.worker.now});
  t.after(()=>worker.dispose());
  assert.ok((await worker.options()).candidates.includes(A));
  worker.policy.enabled=true;
  f.tick(1);
  assert.equal((await worker.cycle(true)).ipv6Public,true);
  assert.equal(f.requests.find(x=>x.url==='https://api6.ipify.org/').o.address,defaultEcho);
  // A successful HTTP response on the wrong peer or with a bad certificate still fails the probe.
  echoValid=false;f.tick(1);
  assert.notEqual((await worker.cycle(true)).ipv6Public,true);
  echoValid=true;echoPeer='2001:db8::fe';f.tick(1);
  assert.notEqual((await worker.cycle(true)).ipv6Public,true);
  await worker.published({target:A});
  assert.equal(f.requests.find(x=>x.url==='http://login.ustb.edu.cn/1.htm').o.address,defaultPortal);

  fs.writeFileSync(file,JSON.stringify({echoIpv6:'::1',portalIpv6:'2001:db8:100::2'}));
  const invalid=new WindowsMv6({root,ops:f.ops,fetch});
  t.after(()=>invalid.dispose());
  assert.equal(invalid.snapshot().status,'EndpointsInvalid');
  const requests=f.requests.length;
  await assert.rejects(invalid.cycle(true),/mv6-endpoints.json/);
  assert.throws(()=>invalid.resume(),/mv6-endpoints.json/);
  assert.equal(invalid.pause().enabled,false);
  fs.writeFileSync(path.join(invalid.root,'original-network.json'),JSON.stringify({active:true}));
  assert.equal((await invalid.fixed({mode:'auto',confirm:true})).canRestoreAutomatic,false);
  assert.equal(f.requests.length,requests);
});
