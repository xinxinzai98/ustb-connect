'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {localDiagnosis}=require('../src/connection-diagnostics.cjs');
const {checkUpdates,newer}=require('../src/check-updates.cjs');

test('local diagnosis runs all four probes with no service or usable interface context',async()=>{
  const reached=[];
  const result=await localDiagnosis({transport:{
    context:async()=>{throw new Error('no Wi-Fi');},
    probePublic:async()=>{reached.push('public');return {state:'online',httpStatus:200};},
    auth:async()=>{reached.push('campus');return {state:'offline'};},
    probe6:async(_,__,allowDefault)=>{assert.equal(allowDefault,true);reached.push('native');return {state:'online'};},
  },proxy:async()=>{reached.push('proxy');return {state:'notChecked'};},contextId:()=> 'fixture'});
  assert.deepEqual(reached,['public','campus','native','proxy']);
  assert.equal(result.public.httpStatus,200);
  assert.equal(result.network.state,'campusOffline');
  assert.equal(result.native.family,6);
  assert.equal(result.proxy.state,'proxyDirect');
  assert.equal(result.resource,undefined);
  assert.equal(result.legacy,undefined);
});
test('local preview never invokes probes and live results are discarded on network change',async()=>{
  assert.equal((await localDiagnosis({preview:true})).public.source,'模拟数据');
  let tick=0;
  assert.deepEqual(await localDiagnosis({transport:{},proxy:()=>{},contextId:()=> ++tick}),{changed:true});
});
test('release checks respect prerelease precedence, pin download pages and tolerate failures',async()=>{
  assert.equal(newer('v1.1.0','1.1.0-beta.6'),true);
  assert.equal(newer('v1.1.0-beta.10','1.1.0-beta.6'),true);
  assert.equal(newer('v1.1.0-beta.5','1.1.0-beta.6'),false);
  const result=await checkUpdates('1.1.0-beta.6',async()=>({
    tag_name:'v1.1.0',name:' Release   title ',html_url:'https://evil.invalid/',
  }));
  assert.deepEqual(result,{state:'available',version:'1.1.0',summary:'Release title',
    url:'https://github.com/xinxinzai98/ustb-connect/releases/tag/v1.1.0'});
  assert.deepEqual(await checkUpdates('1.1.0',async()=>{throw Error('network');}),{state:'unavailable'});
});
