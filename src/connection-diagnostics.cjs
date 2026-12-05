'use strict';
const {createHash,randomUUID}=require('node:crypto');
const {isIP}=require('node:net');
const os=require('node:os');

const session=randomUUID();
function diagnosticContext(interfaces=os.networkInterfaces()){
  const addresses=Object.entries(interfaces).flatMap(([name,items])=>
    items.filter(item=>!item.internal).map(item=>[name,item.family,item.address,item.cidr]));
  return createHash('sha256').update(session).update(JSON.stringify(addresses.sort())).digest('hex');
}
function report(backend,now=Date.now){
  return {backend:{state:backend,checkedAt:now()},public:{state:'notChecked'},resource:{state:'notChecked'},
    legacy:{state:'notChecked'},network:{state:'notChecked'}};
}
function routeKey(info){
  return JSON.stringify([info.interface,info.ssid,info.link,info.routeOk,info.source4,info.source6]);
}
function observation(value,source,now){
  const allowed=['online','dns','tlsError','timeout','intercepted','unavailable','httpDenied','httpError','redirect','noAddress','notChecked'];
  return {
    state:allowed.includes(value.state)?value.state:'unavailable',source,family:4,checkedAt:now(),
    ...(Number.isInteger(value.httpStatus)&&value.httpStatus>=100&&value.httpStatus<=599?{httpStatus:value.httpStatus}:{}),
  };
}
function networkFinding(context,portal,native){
  if(portal.state!=='online')return 'notChecked';
  const shared=/^(?:10\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)/.test(context.source4)&&
    isIP(portal.ipv4)===4&&portal.ipv4!==context.source4;
  if(native.state==='online')return shared?'sharedOnline':'campusOnline';
  if(shared&&!context.source6&&context.hasGlobal6===false)return 'sharedNoIpv6';
  return 'ipv6Unconfirmed';
}
async function proxyFinding({resolveProxy,fetch,now=Date.now}){
  const url='https://api6.ipify.org/';
  const observation=state=>({state,checkedAt:now(),source:'桌面 · 系统代理路径',family:6});
  let route;
  let deadline;
  try{
    route=await Promise.race([resolveProxy(url),new Promise((_,reject)=>{
      deadline=setTimeout(()=>reject(new Error('ProxyTimeout')),3000);
    })]);
  }catch{return observation('proxyUnknown');}finally{clearTimeout(deadline);}
  if(!route||route==='DIRECT')return {state:'notChecked'};
  if(route.split(';').some(item=>item.trim()==='DIRECT'))return observation('proxyUnknown');
  try{
    const response=await fetch(url,{credentials:'omit',redirect:'error',cache:'no-store',signal:AbortSignal.timeout(5000)});
    const address=response.ok?(await response.text()).trim():'';
    return observation(isIP(address)===6?'proxyOnline':'proxyFailed');
  }catch{return observation('proxyFailed');}
}

async function measureConnection({transport,policy,legacy,now=Date.now,contextId=diagnosticContext,signal}){
  const context=contextId();
  const result={context,public:{state:'notChecked'},resource:{state:'notChecked'},legacy:{state:'notChecked'},network:{state:'notChecked'}};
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
      const network=async()=>{
        if(!transport.auth||!transport.probe6)return;
        const [portal,native]=await Promise.all([transport.auth(start,signal),transport.probe6(start,signal)]);
        result.network={state:networkFinding(start,portal,native),checkedAt:now(),source:'后台 · 校园会话与直连 IPv6'};
      };
      await Promise.all([
        sample('public','probePublic','后台 · 公网 HTTPS 探针'),
        sample('resource','probeResource','后台 · ACS HTTPS 探针'),
        network().catch(()=>{}),
      ]);
      const end=await transport.context(policy,signal);
      if(routeKey(start)!==routeKey(end))throw new Error('ContextChanged');
    }
  }catch{
    result.public={state:'notChecked'};
    result.resource={state:'notChecked'};
    result.network={state:'notChecked'};
  }
  await task;
  if(signal?.aborted||context!==contextId())return {...report('changed',now),context:null};
  return result;
}

async function desktopDiagnosis({preview,call,version,now=Date.now,proxy}){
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
    if(proxy&&['campusOnline','sharedOnline'].includes(measures?.network?.state))measures.proxy=await proxy();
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
async function localDiagnosis({preview,transport,policy,proxy,now=Date.now,contextId=diagnosticContext}){
  const context=contextId();
  if(preview)return {
    public:observation({state:'online',httpStatus:200},'模拟数据',now),
    network:{state:'sharedOnline',source:'模拟数据',checkedAt:now()},
    native:{state:'online',source:'模拟数据',family:6,checkedAt:now()},
    proxy:{state:'proxyDirect',source:'模拟数据',checkedAt:now()},
  };
  const signal=AbortSignal.timeout(24000);
  const attempt=async (action,fallback)=>{try{return await action();}catch{return fallback;}};
  const info=await attempt(()=>transport.context(policy,signal),{});
  const [publicResult,portal,native,proxyResult]=await Promise.all([
    attempt(()=>transport.probePublic(info,signal),{state:'unavailable'}),
    attempt(()=>transport.auth(info,signal),{state:'unknown'}),
    attempt(()=>transport.probe6(info,signal,true),{state:'unavailable'}),
    attempt(proxy,{state:'proxyUnknown'}),
  ]);
  if(signal.aborted||context!==contextId())return {changed:true};
  const network=networkFinding(info,portal,native);
  return {
    context,public:observation(publicResult,'桌面 · 公网探针',now),
    network:{state:portal.state==='offline'?'campusOffline':network==='notChecked'?'campusUnknown':network,
      source:'桌面 · 校园会话',checkedAt:now()},
    native:{...observation(native,'桌面 · 直连探针',now),family:6},
    proxy:{...proxyResult,state:proxyResult.state==='notChecked'?'proxyDirect':
      proxyResult.state==='proxyFailed'&&native.state!=='online'?'proxyUnreachable':proxyResult.state},
  };
}

module.exports={diagnosticContext,measureConnection,desktopDiagnosis,localDiagnosis,networkFinding,proxyFinding};
