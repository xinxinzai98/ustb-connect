'use strict';
const fs=require('node:fs');const path=require('node:path');const os=require('node:os');
const {execFile}=require('node:child_process');const {promisify}=require('node:util');
const runFile=promisify(execFile);
const net=require('node:net');const {shellQuote}=require('./installer.cjs');
const actions=new Set(['probe','pause','resume']);
const observedStatuses=new Set(['Online','OnlineSharedBinding','Associated','OtherDeviceBound','ConfirmingFailure','AssociationCooldown','IPv4Unavailable','ProbeOnlyNeedsAssociation']);
const wifiStatuses=new Set(['Online','NetworkChanged','AccountChanged']);
const wifiLabels=new Map([
  ['NoGlobalIPv6','当前 Wi-Fi 尚未分配公网 IPv6'],
  ['NoIPv6Route','当前 Wi-Fi 尚未获得 IPv6 出站路由'],
  ['NoWiFiSource','当前默认 IPv6 出站地址不属于 Wi-Fi'],
  ['PublicProbeFailed','已取得 IPv6，公网验证未通过'],
  ['ObservationUnavailable','本轮无法读取 Wi-Fi IPv6 状态'],
]);
const labels={Online:'IPv6 外网正常',OnlineSharedBinding:'IPv6 外网正常，校园登记另有其他地址',Associated:'关联成功，IPv6 外网正常',OtherDeviceBound:'校园登记为其他地址，本机尚未通过外网验证',ConfirmingFailure:'正在确认 IPv6 连接异常',AssociationCooldown:'等待认证冷却',ManualReviewRequired:'关联结果待复核，已保护暂停',NetworkChanged:'当前网络不匹配，已保护暂停',AccountChanged:'校园会话已变化，已保护暂停',CampusSessionChanged:'校园关联已变化，本轮未提交',IPv4Unavailable:'IPv4 出口待恢复，暂不关联',ProbeUnknown:'本轮检测未完成',ProbeOnlyNeedsAssociation:'本机需要关联，只读检查未提交',Paused:'维护已暂停',WaitingForCheck:'维护已恢复，等待下一轮巡检'};
const scalar=(value,type)=>typeof value===type?value:null;
Object.assign(labels,{FixedAddressUnavailable:'固定地址当前不可用，已保护暂停',FixedSourcePending:'固定地址尚未成为默认出站地址，等待验证',AddressModePending:'地址模式已修改，等待下一轮验证'});

class MacMv6 {
  constructor({root=path.join(os.homedir(),'Library','Application Support','MacMV6Keeper'),platform=process.platform,uid=process.getuid?.(),now=Date.now,run=runFile}={}){
    this.root=root;this.platform=platform;this.uid=uid;this.now=now;this.run=run;this.busy=false;
  }
  read(name){
    const file=path.join(this.root,name),info=fs.lstatSync(file);
    if(!info.isFile()||info.isSymbolicLink()||info.uid!==this.uid||(info.mode&0o077)||info.size>65536)throw new Error('本机 IPv6 维护文件权限或格式不正确');
    const value=JSON.parse(fs.readFileSync(file,'utf8'));
    if(!value||typeof value!=='object'||Array.isArray(value))throw new Error('本机 IPv6 维护数据无效');
    return value;
  }
  snapshot(){
    const base={supported:this.platform==='darwin',installed:false,fresh:false,enabled:false,busy:this.busy};
    if(!base.supported)return {...base,status:'Unsupported',statusLabel:'此入口用于 Mac 本机 IPv6 维护'};
    if(!fs.existsSync(path.join(this.root,'policy.json')))return {...base,status:'NotInstalled',statusLabel:'本机 IPv6 维护尚未配置'};
    try{
      const policy=this.read('policy.json'),state=this.read('state.json');
      if(policy.owner_uid!==this.uid)throw new Error('本机 IPv6 维护用户不匹配');
      let observed=state;
      if(fs.existsSync(path.join(this.root,'last-probe.json'))){const probe=this.read('last-probe.json');if(probe.updated_at>state.updated_at)observed=probe;}
      const checked=scalar(observed.updated_at,'number'),age=checked===null?Infinity:this.now()/1000-checked;
      const enabled=policy.enabled===true,workerAge=typeof state.updated_at==='number'?this.now()/1000-state.updated_at:Infinity;
      const timely=age>=-30&&age<=180&&workerAge>=-30&&workerAge<=180;
      const addressMode=policy.address_mode||'auto';if(!['auto','fixed'].includes(addressMode))throw new Error('地址模式无效');
      const fixedIpv6=scalar(policy.fixed_ipv6,'string');
      const modeMatches=(observed.address_mode||'auto')===addressMode&&(addressMode!=='fixed'||(observed.target_ipv6===fixedIpv6&&observed.default_source_ipv6===fixedIpv6));
      const wifiObservation=addressMode==='auto'&&observed.wifi_only===true&&wifiStatuses.has(observed.status)&&typeof observed.ipv6_public==='boolean';
      const observedStatus=observedStatuses.has(observed.status)||wifiObservation;
      const fresh=enabled&&timely&&observedStatus&&modeMatches;
      const wifiOnly=fresh&&wifiObservation;
      const status=!enabled?'Paused':state.status==='Paused'?'WaitingForCheck':state.blocked?'ManualReviewRequired':!timely?'Stale':observedStatus&&!modeMatches?(addressMode==='fixed'?'FixedSourcePending':'AddressModePending'):observed.status;
      const statusLabel=wifiOnly
        ? (observed.ipv6_public?'当前 Wi-Fi 的 IPv6 外网正常':wifiLabels.get(observed.wifi_ipv6_reason)||'当前 Wi-Fi 的 IPv6 公网验证未通过')
        : (status==='Stale'?'后台状态超过三分钟未更新，请检查':labels[status]||'等待本机后台检查');
      let addressSetting=null,canRestoreAutomatic=false;
      try{
        if(fs.existsSync(path.join(this.root,'address-settings.json'))){const r=this.read('address-settings.json');addressSetting={status:scalar(r.status,'string'),mode:scalar(r.mode,'string'),rollbackConfirmed:r.rollback_confirmed===true};}
        if(fs.existsSync(path.join(this.root,'original-ipv6.json'))){const r=this.read('original-ipv6.json');canRestoreAutomatic=r.owner_uid===this.uid&&r.original_mode==='Automatic'&&(r.active===true||['failed','pending'].includes(addressSetting?.status));}
      }catch{addressSetting={status:'unavailable'};}
      return {...base,installed:true,fresh,enabled,status,statusLabel,wifiOnly,
        checkedAt:!enabled||checked===null?null:checked*1000,intervalSeconds:60,
        ipv6Public:fresh?scalar(observed.ipv6_public,'boolean'):null,ipv4Public:fresh&&!wifiOnly?scalar(observed.ipv4_public,'boolean'):null,
        targetIpv6:fresh?scalar(observed.target_ipv6,'string'):null,boundIpv6:fresh&&!wifiOnly?scalar(observed.bound_ipv6,'string'):null,
        associations:scalar(state.associations,'number'),restores:scalar(state.restores,'number'),
        cooldownUntil:typeof state.last_attempt==='number'?(state.last_attempt+3600)*1000:null,
        protected:state.blocked===true,interface:scalar(policy.interface,'string'),addressMode,fixedIpv6,
        fixedActive:fresh&&addressMode==='fixed',addressSetting,canRestoreAutomatic};
    }catch{return {...base,installed:true,status:'Unavailable',statusLabel:'本机 IPv6 后台状态暂不可读取'};}
  }
  async invokeKeeper(action){
    if(!actions.has(action)&&action!=='address-info')throw new Error('操作不支持：只允许检测、暂停或恢复 IPv6 维护');
    const before=this.snapshot();
    if(!before.installed||['Unsupported','Unavailable'].includes(before.status))throw new Error('本机 IPv6 维护尚不可用');
    if(this.busy)throw new Error('本机 IPv6 后台正在处理上一项操作');
    const script=path.join(this.root,'keeper.py'),info=fs.lstatSync(script);
    if(!info.isFile()||info.isSymbolicLink()||info.uid!==this.uid||(info.mode&0o022))throw new Error('本机 IPv6 维护程序权限不正确');
    this.busy=true;
    try{
      const {stdout}=await this.run('/opt/homebrew/bin/python3',['-I',script,'--home',this.root,action],{timeout:30000,maxBuffer:65536,windowsHide:true});
      const result=JSON.parse(stdout);
      if(result.status==='CycleBusy')throw new Error('后台正在巡检，请稍后重试');
      return result;
    }catch(error){
      if(/^(暂停|恢复|后台正在)/.test(error.message))throw error;
      throw new Error('本机 IPv6 维护操作未完成，请查看状态后重试');
    }finally{this.busy=false;}
  }
  async command(action){
    if(!actions.has(action))throw new Error('操作不支持：只允许检测、暂停或恢复 IPv6 维护');
    const result=await this.invokeKeeper(action);
    if(action==='pause'&&this.read('policy.json').enabled!==false)throw new Error('暂停状态未确认');
    if(action==='resume'&&this.read('policy.json').enabled!==true)throw new Error('恢复状态未确认');
    return {ok:true,action,snapshot:this.snapshot(),message:action==='pause'?'IPv6 自动维护已暂停；当前网络保持连接。':action==='resume'?'IPv6 自动维护已恢复，仍保留其他地址与认证冷却保护。':result.ipv6_public===true?'本机原生 IPv6 外网验证通过。':'只读检测已完成，未提交校园认证。'};
  }
  async addressOptions(){
    const value=await this.invokeKeeper('address-info');
    if(!Array.isArray(value.candidates)||value.candidates.length>16||value.candidates.some(v=>net.isIP(v)!==6)||typeof value.service!=='string'||net.isIP(value.gateway)!==6)throw new Error('本机固定地址信息未确认');
    return {candidates:value.candidates,service:value.service,gateway:value.gateway,prefixLength:value.prefixLength,defaultIpv6:value.defaultIpv6,systemMode:value.systemIpv6?.mode};
  }
  async prepareAddressChange(mode,address,{openPath,folder}){
    if(!['auto','fixed'].includes(mode))throw new Error('地址模式无效');
    const status=this.snapshot();
    if(!status.installed||status.addressSetting?.status==='unavailable')throw new Error('本机地址设置尚不可用');
    if(mode==='fixed'){
      const options=await this.addressOptions();
      if(net.isIP(address)!==6||!options.candidates.includes(address))throw new Error('只能选择本机已有的非临时 IPv6');
    }else if(status.addressMode!=='fixed'&&!status.canRestoreAutomatic)throw new Error('当前没有本工具的固定地址设置');
    const helper=path.join(this.root,'source_settings.py'),info=fs.lstatSync(helper);
    if(!info.isFile()||info.isSymbolicLink()||info.uid!==this.uid||(info.mode&0o022))throw new Error('本机固定地址组件权限不正确');
    fs.mkdirSync(folder,{recursive:true,mode:0o700});
    const command=path.join(folder,'USTB-MV6-Address-Settings.command');
    const args=['/opt/homebrew/bin/python3','-I',helper,'--home',this.root,mode,...(mode==='fixed'?['--address',address]:[])];
    fs.writeFileSync(command,'#!/bin/zsh\n'+args.map(shellQuote).join(' ')+'\nprint "设置窗口结束；请回软件核对状态。"\nread -r "?按回车关闭窗口。"\n',{mode:0o700});
    const error=await openPath(command);if(error)throw new Error('本机地址设置脚本未打开，系统配置未修改');
    return {requested:true,message:'已打开 IPv6 设置脚本；请在系统终端完成管理员验证。软件会以真实出站地址确认是否生效。'};
  }
  async pauseIfInstalled(){
    if(!this.snapshot().installed)return {ok:true,requested:false};
    try{const result=await this.command('pause');return {ok:result.ok,requested:true};}
    catch{return {ok:false,requested:true};}
  }
  logFile(){const file=path.join(this.root,'events.log'),info=fs.lstatSync(file);if(!info.isFile()||info.isSymbolicLink()||info.uid!==this.uid)throw new Error('本机 IPv6 日志文件不正确');return file;}
}
module.exports={MacMv6};
