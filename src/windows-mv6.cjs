'use strict';
const fs=require('node:fs'),path=require('node:path'),net=require('node:net'),crypto=require('node:crypto');
const {request}=require('./transport.cjs');const P=require('./protocol.cjs');
const platform=require('./platform.cjs');const {atomic}=require('./store.cjs');
const configurationLabels={
  EndpointsMissing:'未配置 IPv6 维护探测地址，请由管理员提供 mv6-endpoints.json 并重启后台',
  EndpointsInvalid:'IPv6 维护探测地址配置无效，请检查 mv6-endpoints.json 并重启后台',
};
const labels={NotConfigured:'请初始化本机已登录会话',Paused:'IPv6 维护已暂停',Checking:'正在检测本机 IPv6',Online:'IPv6 外网正常',OnlineSharedBinding:'IPv6 外网正常，校园登记另有其他地址',OtherDeviceBound:'校园登记为其他地址，本机尚未通过外网验证',ConfirmingFailure:'正在确认 IPv6 连接异常',AssociationCooldown:'等待认证冷却',Associated:'IPv6 已关联并通过外网验证',ManualReviewRequired:'关联结果待复核，已停止重试',NetworkChanged:'当前网络不匹配，已保护暂停',AccountChanged:'校园登录会话已变化，已保护暂停',IPv4Unavailable:'IPv4 出口待恢复，暂不关联',FixedSourcePending:'固定地址尚未成为默认出站地址',FixedAddressUnavailable:'选定固定地址当前不可用',AddressModePending:'地址模式已修改，等待验证',ProbeUnknown:'本轮检测未完成',OriginalMonitorActive:'请先暂停账号密码自动重连',CampusSessionChanged:'提交前会话或地址发生变化，本轮取消'};
Object.assign(labels,configurationLabels);
const measured=new Set(['Online','OnlineSharedBinding','Associated','OtherDeviceBound','ConfirmingFailure','AssociationCooldown','IPv4Unavailable']);
Object.assign(labels,{Stale:'后台状态超过三分钟未更新，请检查',ExistingManualOrDhcpIPv6:'此网卡已有手动或 DHCPv6 地址，请先检查原配置',ExistingManualIPv6Route:'此网卡已有手动 IPv6 路由，未覆盖原配置',RestoreOriginalFirst:'请先恢复本工具保存的原 IPv6 配置',FixedAddressDuplicate:'固定地址冲突，已尝试恢复原设置',AddressRollbackRequired:'地址设置恢复未确认，请查看原配置记录',ReceiptInvalid:'原网络配置记录未确认，请检查',ReceiptPathInvalid:'原网络配置记录路径无效'});
function v6(value){if(net.isIP(value)!==6||value.includes('%'))throw new Error('IPv6Invalid');return new URL('http://['+value+']/').hostname.slice(1,-1);}
function inPrefix(value,address,prefix){try{const family=net.isIP(address);if(net.isIP(value)!==family||!Number.isInteger(prefix))return false;const list=new net.BlockList();list.addSubnet(address,prefix,family===6?'ipv6':'ipv4');return list.check(value,family===6?'ipv6':'ipv4');}catch{return false;}}
function hex6(value){const text=v6(value),halves=text.split('::'),a=halves[0]?halves[0].split(':'):[],b=halves[1]?halves[1].split(':'):[];return [...a,...Array(8-a.length-b.length).fill('0'),...b].map(x=>x.padStart(4,'0')).join('');}
function redirect(url,expected){
  const u=new URL(url);if(u.protocol!=='http:'||u.hostname!=='202.204.48.82'||u.port&&u.port!=='80'||u.pathname!=='/1.htm'||u.username||u.password||u.hash||/\s/.test(url))throw new Error('PublishedRedirectInvalid');
  const fields=[...u.searchParams];if(fields.some(([k])=>!['mv6','url'].includes(k))||u.searchParams.getAll('mv6').length!==1||u.searchParams.getAll('url').length>1)throw new Error('PublishedRedirectFieldsInvalid');
  const raw=u.searchParams.get('mv6'),value=raw.includes(':')?v6(raw):/^[a-f0-9]{32}$/i.test(raw)?v6(raw.match(/.{4}/g).join(':')):'';
  if(value!==v6(expected))throw new Error('PublishedRedirectSourceMismatch');return {u,raw};
}
function restoreUrl(url,target,previous){const {u,raw}=redirect(url,target),hex=hex6(previous);u.searchParams.set('mv6',raw.includes(':')?hex.match(/.{4}/g).join(':'):hex);return u.href;}
class Guard extends Error{constructor(status){super(status);this.status=status;}}
function read(file,fallback){if(!fs.existsSync(file))return structuredClone(fallback);if(fs.lstatSync(file).isSymbolicLink()||fs.statSync(file).size>262144)throw new Error('MV6DataInvalid');return JSON.parse(fs.readFileSync(file,'utf8'));}
function save(file,value){atomic(file,JSON.stringify(value,null,2)+'\n');const fd=fs.openSync(file,'r+');try{fs.fsyncSync(fd);}finally{fs.closeSync(fd);}}

function loadEndpoints(root){
  try{
    const file=path.join(root,'mv6-endpoints.json');
    if(!fs.existsSync(file))return {error:'EndpointsMissing'};
    const data=read(file,null);
    if(!P.global6(data?.echoIpv6)||!P.global6(data?.portalIpv6))return {error:'EndpointsInvalid'};
    return {echoIpv6:v6(data.echoIpv6),portalIpv6:v6(data.portalIpv6)};
  }catch{return {error:'EndpointsInvalid'};}
}

class WindowsOps {
  constructor({echoIpv6,run=platform.run,ps=platform.powershell,script=path.join(__dirname,'..','service','mv6-windows.ps1')}={}){this.run=run;this.ps=ps;this.script=script;this.echoIpv6=echoIpv6;}
  async call(action,body={},signal){
    const text=await this.run(this.ps(),['-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',this.script],{input:JSON.stringify({action,...body,echoIpv6:this.echoIpv6}),signal,timeout:60000});
    const value=JSON.parse(text);if(value.ok!==true)throw new Guard(value.status||'ProbeUnknown');return value.result;
  }
  context(scope,signal){return this.call('context',{guid:scope?.guid||''},signal);}
  fixed(scope,address,receipt){return this.call('fixed',{guid:scope.guid,address,receipt});}
  restore(scope,receipt){return this.call('restore',{guid:scope.guid,receipt});}
}

function validContext(c,scope){
  if(!c?.adapter?.hardware||!c.adapter.up||!c.adapter.guid||c.route4?.interfaceIndex!==c.adapter.index||c.route6?.interfaceIndex!==c.adapter.index||net.isIP(c.route4?.source)!==4||/^169\.254\./.test(c.route4.source)||!P.global6(c.route6?.source))throw new Guard('NetworkChanged');
    const source=v6(c.route6.source),owned=(c.addresses||[]).filter(x=>x.preferred&&P.global6(x.ip)).map(x=>v6(x.ip));
  if(!owned.includes(source))throw new Guard('NetworkChanged');
  if(scope&&(c.adapter.guid.toLowerCase()!==scope.guid.toLowerCase()||!inPrefix(c.route4.source,scope.source4,scope.prefix4)||c.route4.nextHop!==scope.gateway4||!inPrefix(source,scope.source6,scope.prefix6)))throw new Guard('NetworkChanged');
  return {source4:c.route4.source,target:source,owned,context:c};
}

class WindowsMv6 {
  constructor({root,ops,fetch=request,now=Date.now,legacyRunning=()=>false,sleep=ms=>new Promise(r=>setTimeout(r,ms))}={}){
    this.root=path.join(root,'mv6');if(fs.existsSync(this.root)&&fs.lstatSync(this.root).isSymbolicLink())throw new Error('MV6PathInvalid');fs.mkdirSync(this.root,{recursive:true,mode:0o700});
    this.endpoints=loadEndpoints(root);this.ops=ops??new WindowsOps(this.endpoints);this.fetch=fetch;this.now=now;this.legacyRunning=legacyRunning;this.sleep=sleep;
    this.policy=read(path.join(this.root,'policy.json'),{enabled:false,addressMode:'auto'});this.state=read(path.join(this.root,'state.json'),{status:'NotConfigured',associations:0,restores:0});
    // A new worker must measure its own connection before presenting a previous success.
    this.probe=null;this.state.checkedAt=null;this.state.updatedAt=this.now();this.state.status=this.policy.scope?(this.policy.enabled?'Checking':'Paused'):'NotConfigured';this.busy=false;this.controller=null;this.generation=0;this.timer=null;
  }
  requireEndpoints(){if(this.endpoints.error)throw new Error(configurationLabels[this.endpoints.error]);}
  savePolicy(){save(path.join(this.root,'policy.json'),this.policy);}
  saveState(){save(path.join(this.root,'state.json'),this.state);}
  snapshot(){
    const configured=Boolean(this.policy.scope&&this.policy.uidHash),observation=this.probe?.updatedAt>this.state.updatedAt?this.probe:this.state;
    const mode=this.policy.addressMode||'auto',modeMatches=observation.addressMode===mode&&(mode!=='fixed'||observation.target===this.policy.fixedIpv6&&observation.defaultSource===this.policy.fixedIpv6);
    const timely=typeof observation.checkedAt==='number'&&this.now()-observation.checkedAt>=-30000&&this.now()-observation.checkedAt<=180000;
    const fresh=!this.endpoints.error&&configured&&this.policy.enabled===true&&!this.state.blocked&&measured.has(observation.status)&&timely&&modeMatches;
    const status=this.endpoints.error||(!configured?'NotConfigured':!this.policy.enabled?'Paused':this.state.blocked?'ManualReviewRequired':measured.has(observation.status)&&!timely?'Stale':measured.has(observation.status)&&!modeMatches?'AddressModePending':observation.status);
    return {supported:true,installed:true,configured,enabled:this.policy.enabled===true,busy:this.busy,fresh,status,statusLabel:labels[status]||'后台等待检查',
      checkedAt:observation.checkedAt||null,intervalSeconds:60,ipv4Public:fresh?observation.ipv4:null,ipv6Public:fresh?observation.public:null,
      targetIpv6:fresh?observation.target:null,boundIpv6:fresh?observation.bound:null,interface:this.policy.scope?.alias||'',
      associations:this.state.associations||0,restores:this.state.restores||0,cooldownUntil:this.state.lastAttempt?this.state.lastAttempt+3600000:null,
      protected:this.state.blocked===true,addressMode:mode,fixedIpv6:this.policy.fixedIpv6||null,fixedActive:fresh&&mode==='fixed',canRestoreAutomatic:Boolean(read(path.join(this.root,'original-network.json'),{}).active),platform:'win32'};
  }
  log(){const file=path.join(this.root,'events.jsonl');if(fs.existsSync(file)&&fs.statSync(file).size>262144)fs.renameSync(file,file+'.1');fs.appendFileSync(file,JSON.stringify({time:this.now(),...this.snapshot()})+'\n',{mode:0o600});}
  async options({enroll=false}={}){this.requireEndpoints();if(this.busy)throw new Error('后台正在处理上一项操作');const scope=enroll?null:this.policy.scope,c=await this.ops.context(scope);validContext(c,scope);return {candidates:c.addresses.filter(x=>x.preferred&&!x.skip&&x.stable&&P.global6(x.ip)).map(x=>v6(x.ip)),service:c.adapter.alias,guid:c.adapter.guid,interfaceIndex:c.adapter.index,gateway:c.route6.nextHop,prefixLength:c.route6.prefixLength,defaultIpv6:v6(c.route6.source),systemMode:this.policy.addressMode==='fixed'?'Manual':'Automatic'};}
  async campus(source,signal){const r=await this.fetch(P.PORTAL+'/drcom/chkstatus?callback=dr1002&jsVersion=4.1&v='+this.now(),{family:4,localAddress:source,signal});const raw=P.jsonp(r.text),a=r.status===200?P.authState(r.text):{state:'unknown'};if(r.localIP!==source||r.remoteIP!=='202.204.48.66'||a.state!=='online'||!a.uid||net.isIP(a.ipv4)!==4||typeof raw?.v6ip!=='string'||raw.v6ip&&net.isIP(raw.v6ip)!==6)throw new Guard('AccountChanged');return {...a,hash:crypto.createHash('sha256').update(a.uid).digest('hex')};}
  async enroll({guid,confirm}){
    this.requireEndpoints();
    if(confirm!==true||typeof guid!=='string'||!guid||this.busy||this.legacyRunning())throw new Error('请先停止账号密码重连，再确认初始化本机免密码维护');
    if(this.policy.addressMode==='fixed'||read(path.join(this.root,'original-network.json'),{}).active)throw new Error('请先恢复原 IPv6 配置，再重新初始化');
    this.busy=true;try{
      const c=await this.ops.context({guid}),s=validContext(c);if(c.adapter.guid.toLowerCase()!==guid.toLowerCase())throw new Guard('NetworkChanged');const a=await this.campus(s.source4);
      if(this.policy.uidHash!==a.hash||this.policy.scope?.guid!==c.adapter.guid)this.state.lastSuccessful=null;
      this.policy={enabled:false,addressMode:'auto',uidHash:a.hash,campus4:a.ipv4,scope:{guid:c.adapter.guid,alias:c.adapter.alias,source4:s.source4,prefix4:c.route4.prefixLength,gateway4:c.route4.nextHop,source6:s.target,prefix6:c.route6.prefixLength}};
      this.savePolicy();this.observe(this.state,'Paused');this.state.failures=0;this.probe=null;this.saveState();return this.snapshot();
    }finally{this.busy=false;}
  }
  async sample(signal){
    if(this.policy.addressMode!=='fixed'&&read(path.join(this.root,'original-network.json'),{}).active)throw new Guard('AddressRollbackRequired');
    const c=await this.ops.context(this.policy.scope,signal),s=validContext(c,this.policy.scope);
    if(this.policy.addressMode==='fixed'){
      if(!s.owned.includes(this.policy.fixedIpv6))throw new Guard('FixedAddressUnavailable');
      if(!c.addresses.some(x=>P.global6(x.ip)&&v6(x.ip)===this.policy.fixedIpv6&&x.prefixOrigin==='Manual'&&!x.skip))throw new Guard('FixedSourcePending');
      if(s.target!==this.policy.fixedIpv6)throw new Guard('FixedSourcePending');
    }
    const a=await this.campus(s.source4,signal);if(a.hash!==this.policy.uidHash||a.ipv4!==this.policy.campus4)throw new Guard('AccountChanged');
    let bound='::';try{bound=v6(a.ipv6||'::');}catch{throw new Guard('AccountChanged');}
    let public6=false,ipv4=false;
    try{const r=await this.fetch('https://api6.ipify.org/',{family:6,localAddress:s.target,address:this.endpoints.echoIpv6,signal});public6=r.status===200&&r.certificateValid&&v6(r.localIP)===s.target&&v6(r.text.trim())===s.target&&v6(r.remoteIP)===this.endpoints.echoIpv6;}catch(e){if(signal?.aborted)throw e;}
    try{const r=await this.fetch('https://www.baidu.com/',{family:4,localAddress:s.source4,signal,method:'HEAD'});ipv4=r.certificateValid&&r.status>=100&&r.status<=599&&r.localIP===s.source4&&net.isIP(r.remoteIP)===4;}catch(e){if(signal?.aborted)throw e;}
    return {...s,bound,public:public6,ipv4,addressMode:this.policy.addressMode||'auto',defaultSource:s.target};
  }
  allowed(s,expected){return expected!==undefined?s.bound===expected:['::',...s.owned,this.state.lastSuccessful].includes(s.bound);}
  async published(s,signal){const r=await this.fetch('http://login.ustb.edu.cn/1.htm',{family:6,localAddress:s.target,address:this.endpoints.portalIpv6,signal});if(![301,302,303,307,308].includes(r.status)||typeof r.headers.location!=='string')throw new Error('PublishedRedirectMissing');redirect(r.headers.location,s.target);return r.headers.location;}
  async link(url,s,expectedBound,expectedAddress,signal,generation){
    redirect(url,expectedAddress);const fresh=await this.ops.context(this.policy.scope,signal),c=validContext(fresh,this.policy.scope),a=await this.campus(c.source4,signal);
    if(generation!==this.generation||!this.policy.enabled||c.target!==s.target||c.source4!==s.source4||a.hash!==this.policy.uidHash||a.ipv4!==this.policy.campus4||v6(a.ipv6||'::')!==expectedBound)throw new Guard('CampusSessionChanged');
    await this.fetch(url,{family:4,localAddress:c.source4,signal});
  }
  observe(state,status,s){state.status=status;state.updatedAt=this.now();if(s){state.checkedAt=this.now();for(const k of ['target','bound','public','ipv4','addressMode','defaultSource'])state[k]=s[k];}else{state.checkedAt=null;state.public=null;state.ipv4=null;}return state;}
  reset(state){state.failures=0;state.lastFailure=0;}
  async cycle(readOnly=false,expected,expectedTarget){
    this.requireEndpoints();
    if(this.busy)throw new Error('后台正在处理上一项操作');if(!this.policy.scope)throw new Error('请先初始化本机免密码维护');
    if(!this.policy.enabled&&!readOnly)return this.snapshot();
    this.busy=true;const generation=this.generation,controller=new AbortController();this.controller=controller;const signal=controller.signal,work=readOnly?structuredClone(this.state):this.state;
    try{
      if(!readOnly&&this.legacyRunning())throw new Guard('OriginalMonitorActive');
      const before=await this.sample(signal);this.observe(work,'Checking',before);
      if(signal.aborted||generation!==this.generation)throw new Error('Cancelled');
      if(expectedTarget&&before.target!==expectedTarget)throw new Guard('CampusSessionChanged');
      if(before.public&&(!work.blocked||before.ipv4)){this.reset(work);if(!readOnly){work.blocked=false;work.lastSuccessful=before.target;}this.observe(work,this.allowed(before)?'Online':'OnlineSharedBinding',before);}
      else if(work.blocked)this.observe(work,'ManualReviewRequired',before);
      else if(!this.allowed(before,expected)){this.reset(work);this.observe(work,'OtherDeviceBound',before);}
      else if(!before.ipv4){this.reset(work);this.observe(work,'IPv4Unavailable',before);}
      else if(readOnly)this.observe(work,'ConfirmingFailure',before);
      else{
        if(work.failureTarget!==before.target||this.now()-(work.lastFailure||0)>180000||this.now()<work.lastFailure)this.reset(work);
        work.failureTarget=before.target;work.lastFailure=this.now();work.failures=(work.failures||0)+1;
        if(expected===undefined&&work.failures<3)this.observe(work,'ConfirmingFailure',before);
        else if(this.now()-(work.lastAttempt||0)<3600000)this.observe(work,'AssociationCooldown',before);
        else{
          const url=await this.published(before,signal),fresh=await this.sample(signal);
          if(fresh.public){this.reset(work);work.lastSuccessful=fresh.target;this.observe(work,this.allowed(fresh)?'Online':'OnlineSharedBinding',fresh);}
          else if(fresh.target!==before.target||fresh.source4!==before.source4||fresh.bound!==before.bound||!fresh.ipv4||!this.allowed(fresh,expected))throw new Guard('CampusSessionChanged');
          else{
            if(generation!==this.generation||!this.policy.enabled)throw new Error('Cancelled');
            work.lastAttempt=this.now();work.associations=(work.associations||0)+1;work.blocked=true;this.saveState();
            try{await this.link(url,fresh,fresh.bound,fresh.target,signal,generation);}catch(e){if(e instanceof Guard){work.blocked=false;throw e;}if(signal.aborted)throw e;}
            await this.sleep(1000);if(generation!==this.generation||signal.aborted)throw new Error('Cancelled');
            const after=await this.sample(signal);
            if(after.public&&after.ipv4){this.reset(work);work.blocked=false;work.lastSuccessful=after.target;this.observe(work,after.bound===after.target?'Associated':'OnlineSharedBinding',after);}
            else{
              if(after.ipv4&&after.bound===fresh.target&&fresh.bound!=='::'){
                work.restores=(work.restores||0)+1;this.saveState();try{await this.link(restoreUrl(url,fresh.target,fresh.bound),fresh,fresh.target,fresh.bound,signal,generation);}catch{}
              }
              this.observe(work,'ManualReviewRequired',after);
            }
          }
        }
      }
    }catch(e){this.reset(work);this.observe(work,signal.aborted||generation!==this.generation?'Paused':e instanceof Guard?e.status:work.blocked?'ManualReviewRequired':'ProbeUnknown');}
    finally{
      try{if(readOnly){this.probe=work;save(path.join(this.root,'probe.json'),work);}else{this.saveState();this.log();}}
      finally{if(this.controller===controller)this.controller=null;this.busy=false;}
    }
    return this.snapshot();
  }
  resume(){this.requireEndpoints();if(!this.policy.scope)throw new Error('请先初始化本机免密码维护');if(this.legacyRunning())throw new Error('请先暂停账号密码自动重连');const previous=this.policy.enabled;this.policy.enabled=true;try{this.savePolicy();}catch(error){this.policy.enabled=previous;throw error;}this.startTimer();void this.cycle().catch(()=>{});return this.snapshot();}
  async associateOnce({confirm,expectedBound,target}){if(confirm!==true||!this.policy.enabled)throw new Error('请先启用维护并确认一次关联的影响');return this.cycle(false,v6(expectedBound),v6(target));}
  pause(){this.policy.enabled=false;this.generation++;this.controller?.abort();this.observe(this.state,'Paused');this.savePolicy();this.saveState();return this.snapshot();}
  startTimer(){if(!this.timer){this.timer=setInterval(()=>{if(this.policy.enabled)void this.cycle().catch(()=>{});},60000);this.timer.unref?.();}}
  dispose(){clearInterval(this.timer);this.timer=null;this.controller?.abort();}
  async fixed({mode,address,confirm}){
    if(mode==='fixed')this.requireEndpoints();
    if(confirm!==true||!['fixed','auto'].includes(mode)||!this.policy.scope||this.busy||this.legacyRunning())throw new Error('请先暂停其他网络操作，再确认地址设置范围');
    const old=read(path.join(this.root,'original-network.json'),{});if(mode==='auto'&&!old.active)throw new Error('当前没有本工具保存的固定配置');
    this.busy=true;
    try{
      const receipt=path.join(this.root,'original-network.json');
      if(mode==='fixed'){
        const c=await this.ops.context(this.policy.scope);validContext(c,this.policy.scope);address=v6(address);
        if(!c.addresses.some(x=>x.preferred&&!x.skip&&x.stable&&P.global6(x.ip)&&v6(x.ip)===address))throw new Error('只能选择本机已有的非临时 IPv6');
        const result=await this.ops.fixed(this.policy.scope,address,receipt);
        if(v6(result.source)!==address)throw new Error('固定出站地址未确认');
        this.policy.addressMode='fixed';this.policy.fixedIpv6=address;
      }else{await this.ops.restore(this.policy.scope,receipt);this.policy.addressMode='auto';delete this.policy.fixedIpv6;}
      this.savePolicy();this.observe(this.state,'AddressModePending');this.probe=null;this.saveState();return this.snapshot();
    }catch(error){this.observe(this.state,error instanceof Guard?error.status:'AddressRollbackRequired');this.probe=null;this.saveState();throw new Error(labels[this.state.status]||'本机地址设置未确认，请查看原配置记录');
    }finally{this.busy=false;}
  }
  diagnostics(){const file=path.join(this.root,'events.jsonl');let events=[];if(fs.existsSync(file))events=fs.readFileSync(file,'utf8').split('\n').slice(-100).flatMap(line=>{try{return [JSON.parse(line)];}catch{return [];}});return {snapshot:this.snapshot(),events};}
}
module.exports={WindowsMv6,WindowsOps,Guard,v6,hex6,inPrefix,redirect,restoreUrl,validContext};
