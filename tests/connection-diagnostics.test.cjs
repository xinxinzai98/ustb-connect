'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {desktopDiagnosis,measureConnection}=require('../src/connection-diagnostics.cjs');
const {probeResource}=require('../src/transport.cjs');
const {legacyTask}=require('../src/platform.cjs');

const context={interface:'Fixture',ssid:'Synthetic',link:true,routeOk:true,source4:'192.0.2.4'};
test('samples each result on the same context and returns only public fields',async()=>{
  let clock=100;
  const trace=[];
  const transport={
    context:async()=>{trace.push('context');return context;},
    probePublic:async info=>{assert.equal(info,context);trace.push('public');return {state:'online',httpStatus:204,localIP:'192.0.2.4'};},
    probeResource:async info=>{assert.equal(info,context);trace.push('resource');return {state:'httpDenied',httpStatus:403,cookie:'private',text:'private'};},
  };
  const result=await measureConnection({transport,policy:{},legacy:async()=> 'conflict',contextId:()=> 'same',now:()=>clock++});
  assert.deepEqual(trace,['context','public','resource','context']);
  assert.equal(result.legacy.state,'conflict');
  assert.deepEqual(result.public,{state:'online',source:'后台 · 公网 HTTPS 探针',family:4,checkedAt:result.public.checkedAt,httpStatus:204});
  assert.equal(result.resource.httpStatus,403);
  assert.ok(result.public.checkedAt<result.resource.checkedAt);
  assert.deepEqual(new Set([result.public.checkedAt,result.resource.checkedAt,result.legacy.checkedAt]),new Set([100,101,102]));
  assert.doesNotMatch(JSON.stringify(result),/private|192\.0\.2|Synthetic/);
});

test('no Wi-Fi or changed route leaves probes unchecked and task errors remain unknown',async()=>{
  for(const start of [{...context,link:false},context]){
    let samples=0;
    const transport={context:async()=>samples?{...start,interface:'Changed'}:start,
      probePublic:async()=>{samples++;return {state:'online'};},probeResource:async()=>({state:'online'})};
    const result=await measureConnection({transport,policy:{},legacy:async()=>{throw new Error('Access denied');}});
    assert.deepEqual(result.public,{state:'notChecked'});
    assert.deepEqual(result.resource,{state:'notChecked'});
    assert.equal(result.legacy.state,'unknown');
    assert.equal(samples,start.link?1:0);
  }
});

test('fixed HTTPS HEAD keeps only status and distinguishes DNS, TLS, timeout, refusal and redirect',async()=>{
  const responses=[
    [{status:403},'httpDenied'],[{status:302},'redirect'],[{status:405},'httpError'],
    [{code:'ENOTFOUND'},'dns'],[{code:'CERT_HAS_EXPIRED'},'tlsError'],[{code:'RequestTimeout'},'timeout'],
  ];
  for(const [response,state] of responses){
    const result=await probeResource(context,undefined,async(url,options)=>{
      assert.equal(url,'https://pubs.acs.org/series/symposium');
      assert.deepEqual(options,{method:'HEAD',family:4,localAddress:context.source4,signal:undefined});
      if(response.code)throw response;
      return {...response,certificateValid:true,localIP:context.source4,headers:{location:'private',cookie:'private'},text:'private'};
    });
    assert.deepEqual(result,response.status?{state,httpStatus:response.status}:{state});
  }
});

test('Windows task scope is fixed and query failures do not become absence',async()=>{
  assert.equal(await legacyTask(null,{platform:'win32',query:async script=>{
    assert.match(script,/Get-ScheduledTask -TaskName 'BKQL-Reconnect-Boot' -ErrorAction Stop/);
    assert.match(script,/BKQL-Reconnect-Boot/);
    assert.doesNotMatch(script,/Start-ScheduledTask|Stop-ScheduledTask/);
    return 'conflict';
  }}),'conflict');
  assert.equal(await legacyTask(null,{platform:'win32',query:async()=>{throw new Error('Access denied');}}),'unknown');
  assert.equal(await legacyTask(null,{platform:'darwin',query:async()=>assert.fail('macOS query')}),'unsupported');
});

test('desktop distinguishes disconnected, incompatible, unsupported and isolated preview',async()=>{
  const version='fixture';
  for(const [call,state] of [
    [async()=>{throw Error('disconnected');},'unavailable'],
    [async()=>({version:'old',mode:'system'}),'incompatible'],
    [async()=>({version,mode:'system'}),'unsupported'],
  ]){
    const result=await desktopDiagnosis({call,version});
    assert.equal(result.backend.state,state);
    assert.equal(result.public.state,'notChecked');
  }
  const preview=await desktopDiagnosis({preview:true,call:async()=>assert.fail('preview contacted service')});
  assert.equal(preview.backend.state,'simulated');
  assert.equal(preview.resource.httpStatus,403);
});

test('desktop drops measurements from a changed or disconnected backend',async()=>{
  for(const expected of ['changed','unavailable']){
    let statuses=0;
    const result=await desktopDiagnosis({version:'fixture',call:async method=>{
      if(method==='connectionDiagnostics')return {context:'original',public:{state:'online'}};
      if(++statuses>1&&expected==='unavailable')throw Error('disconnected');
      return {version:'fixture',mode:'system',diagnosticContext:statuses===1?'original':'new'};
    }});
    assert.equal(result.backend.state,expected);
    assert.equal(result.public.state,'notChecked');
  }
});
