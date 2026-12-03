'use strict';
const {createHash,randomUUID}=require('node:crypto');
const os=require('node:os');

const session=randomUUID();
function diagnosticContext(interfaces=os.networkInterfaces()){
  const addresses=Object.entries(interfaces).flatMap(([name,items])=>
    items.filter(item=>!item.internal).map(item=>[name,item.family,item.address,item.cidr]));
  return createHash('sha256').update(session).update(JSON.stringify(addresses.sort())).digest('hex');
}
function report(backend,now=Date.now){
  return {backend:{state:backend,checkedAt:now()},public:{state:'notChecked'},resource:{state:'notChecked'},
    legacy:{state:'notChecked'}};
}
function routeKey(info){
  return JSON.stringify([info.interface,info.ssid,info.link,info.routeOk,info.source4]);
}
function observation(value,source,now){
  const allowed=['online','dns','tlsError','timeout','intercepted','unavailable','httpDenied','httpError','redirect','noAddress','notChecked'];
  return {
    state:allowed.includes(value.state)?value.state:'unavailable',source,family:4,checkedAt:now(),
    ...(Number.isInteger(value.httpStatus)&&value.httpStatus>=100&&value.httpStatus<=599?{httpStatus:value.httpStatus}:{}),
  };
}
async function measureConnection({transport,policy,legacy,now=Date.now,contextId=diagnosticContext,signal}){
  const context=contextId();
  const result={context,public:{state:'notChecked'},resource:{state:'notChecked'},legacy:{state:'notChecked'}};
  const task=Promise.resolve().then(()=>legacy(signal)).catch(()=> 'unknown').then(state=>{
    result.legacy={state:['conflict','inactive','absent','unsupported'].includes(state)?state:'unknown',checkedAt:now(),
      source:'Windows 计划任务'};
  });
  try{
    const start=await transport.context(policy,signal);
    if(start.link&&start.routeOk&&start.source4){
      const sample=async (key,method,source)=>{
        let value;
        try{value=await transport[method](start,signal);}catch{value={state:'unavailable'};}
        result[key]=observation(value,source,now);
      };
      await Promise.all([
        sample('public','probePublic','后台 · 公网 HTTPS 探针'),
        sample('resource','probeResource','后台 · ACS HTTPS 探针'),
      ]);
      const end=await transport.context(policy,signal);
      if(routeKey(start)!==routeKey(end))throw new Error('ContextChanged');
    }
  }catch{
    result.public={state:'notChecked'};
    result.resource={state:'notChecked'};
  }
  await task;
  if(signal?.aborted||context!==contextId())return {...report('changed',now),context:null};
  return result;
}

async function desktopDiagnosis({preview,call,version,now=Date.now}){
  if(preview){
    const result=report('simulated',now);
    result.public=observation({state:'online',httpStatus:200},'隔离预览 · 模拟公网',now);
    result.resource=observation({state:'httpDenied',httpStatus:403},'隔离预览 · 模拟 ACS',now);
    return result;
  }
  let status;
  try{status=await call('status',{},undefined,{timeout:2500});}catch{return report('unavailable',now);}
  if(status?.version!==version||status?.mode!=='system')return report('incompatible',now);
  if(!status.diagnosticContext)return report('unsupported',now);
  const result=report('connected',now);
  try{
    const measures=await call('connectionDiagnostics',{},undefined,{timeout:35000});
    const current=await call('status',{},undefined,{timeout:2500});
    if(current?.version!==version||current?.mode!=='system')return report('incompatible',now);
    if(measures?.context!==status.diagnosticContext||current.diagnosticContext!==measures.context)return report('changed',now);
    return {...measures,backend:result.backend};
  }catch{
    try{
      const current=await call('status',{},undefined,{timeout:2500});
      if(current?.version!==version||current?.mode!=='system')return report('incompatible',now);
      if(!current.diagnosticContext)return report('unsupported',now);
      return report('failed',now);
    }catch{return report('unavailable',now);}
  }
}
module.exports={diagnosticContext,measureConnection,desktopDiagnosis};
