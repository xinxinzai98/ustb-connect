'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {associationUrl,discoverMv6,maintainMv6}=require('../src/native-mv6.cjs');
const {networkFinding,proxyFinding}=require('../src/connection-diagnostics.cjs');

const context={link:true,routeOk:true,interface:'Fixture',ssid:'Campus fixture',source4:'192.168.42.2',source6:'2001:db8::2'};
const auth={state:'online',uid:'synthetic',ipv4:'192.0.2.8',ipv6:''};
const address='192.0.2.10';
const location=`http://${address}/1.htm?mv6=20010db8000000000000000000000002`;

test('MV6 discovers a fresh address from fixed university DNS and does not follow redirects',async()=>{
  const trace=[];
  const result=await discoverMv6(context,undefined,{
    lookup:async(host,family)=>{trace.push([host,family]);return family===6?['2001:db8::99']:[address];},
    read:async(url,options)=>{
      assert.equal(url,'http://login.ustb.edu.cn/');
      assert.equal(options.family,6);
      assert.equal(options.localAddress,context.source6);
      assert.equal(options.address,'2001:db8::99');
      return {status:302,headers:{location},localIP:context.source6,remoteIP:'2001:db8::99'};
    },
  });
  assert.deepEqual(result,{url:location,address});
  assert.ok(trace.every(([host])=>['login.ustb.edu.cn','cipp.ustb.edu.cn'].includes(host)));
  for(const invalid of [location.replace(address,'198.51.100.10'),location+'#fragment',
    location+'&mv6=other',location.replace('/1.htm','/other'),location.replace(/0002$/,'0003')]){
    assert.throws(()=>associationUrl(invalid,context.source6,new Map([[address,address]])));
  }
});

function fixture(){
  let runtime,now=100000,submissions=0;
  const transport={
    discoverMv6:async()=>({url:location,address}),
    context:async()=>context,auth:async()=>auth,
    submitMv6:async()=>{assert.ok(runtime?.at);submissions++;},
    probe6:async()=>({state:'online'}),
  };
  return {transport, count:()=>submissions, advance:ms=>{now+=ms;}, get runtime(){return runtime;},
    run:(overrides={})=>maintainMv6({transport,context,auth,previous:runtime,policy:{},now:()=>now,
      reserve:async value=>{runtime=value;},verify:()=>{},settle:async()=>{},...overrides})};
}
test('MV6 protects other bindings and rechecks context before submitting',async()=>{
  const f=fixture();
  assert.equal((await f.run({auth:{...auth,ipv6:'2001:db8::5'}})).state,'otherBinding');
  f.transport.context=async()=>({...context,source6:'2001:db8::3'});
  assert.equal((await f.run()).state,'changed');
  assert.equal(f.count(),0);
});
test('MV6 reserves attempts before submission, backs off on failure and permits known privacy rotation',async()=>{
  const f=fixture();
  assert.equal((await f.run()).state,'online');
  assert.equal(f.count(),1);
  assert.equal((await f.run()).state,'backoff');
  f.advance(3600001);
  const rotated={...context,source6:'2001:db8::3'};
  const stillBound={...auth,ipv6:context.source6};
  f.transport.context=async()=>rotated;
  f.transport.auth=async()=>stillBound;
  f.transport.discoverMv6=async()=>({url:location.replace(/0002$/,'0003'),address});
  f.transport.probe6=async()=>({state:'unavailable'});
  assert.equal((await f.run({context:rotated,auth:stillBound})).state,'backoff');
  assert.equal(f.count(),2);
  f.advance(3600001);
  const restarted=fixture();
  assert.equal((await restarted.run({context:rotated,auth:stillBound,previous:f.runtime,now:()=>f.runtime.at+3600001})).state,'backoff');
  assert.equal(restarted.count(),0);
});
test('diagnosis reports only observed native and proxy evidence',async()=>{
  assert.equal(networkFinding({...context,source6:'',hasGlobal6:false},auth,{state:'noAddress'}),'sharedNoIpv6');
  assert.equal(networkFinding(context,auth,{state:'online'}),'sharedOnline');
  assert.equal(networkFinding(context,{...auth,state:'unknown'},{state:'online'}),'notChecked');
  const result=await proxyFinding({resolveProxy:async()=> 'PROXY fixture',fetch:async(url,options)=>{
    assert.equal(url,'https://api6.ipify.org/');
    assert.equal(options.credentials,'omit');
    return {ok:false};
  }});
  assert.equal(result.state,'proxyFailed');
  assert.equal((await proxyFinding({resolveProxy:async()=> 'DIRECT',fetch:async()=>assert.fail()})).state,'notChecked');
});

test('running engine samples native IPv6 before status and never sends IPv4 credentials for IPv6',async t=>{
  const {Engine}=require('../src/engine.cjs');
  const trace=[];
  let submitted=false;
  const transport={
    context:async()=>context,
    auth:async()=>{trace.push('status');return auth;},
    probe4:async()=>({state:'online'}),
    probe6:async()=>{trace.push('native');return {state:submitted?'online':'unavailable'};},
    discoverMv6:async()=>({url:location,address}),
    submitMv6:async()=>{assert.ok(trace.includes('durable'));submitted=true;},
    login:async()=>assert.fail('password login for IPv6'),
  };
  const engine=new Engine({transport,data:{settings:{ssid:context.ssid,nativeMv6:true}},sleep:async()=>{},
    persist:async value=>{if(value.runtime.nativeMv6?.at)trace.push('durable');}});
  t.after(()=>engine.dispose());
  engine.state.running=true;
  await engine.check();
  assert.deepEqual(trace.slice(0,2),['native','status']);
  assert.equal(submitted,true);
  assert.equal(engine.state.ipv6,'online');
});

test('fresh online status cancels a pending IPv4 password submission',async t=>{
  const {Engine}=require('../src/engine.cjs');
  let calls=0;
  const transport={
    context:async()=>context,
    auth:async()=>++calls===1?{state:'offline'}:auth,
    login:async()=>assert.fail('shared session would be replaced'),
  };
  const engine=new Engine({transport,data:{settings:{ssid:context.ssid}}});
  t.after(()=>engine.dispose());
  await engine.upsert({username:'fixture',password:'fixture-only'});
  await engine.check({manualLogin:true});
  assert.equal(calls,2);
  assert.equal(engine.state.campus,'online');
});
