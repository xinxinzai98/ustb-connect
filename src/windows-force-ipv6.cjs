'use strict';
const {execFile}=require('node:child_process');
const {createHash}=require('node:crypto');
const fs=require('node:fs');
const net=require('node:net');
const path=require('node:path');
const {promisify}=require('node:util');
const {setTimeout:delay}=require('node:timers/promises');
const {configuration,TUN_PORT,exitTargets,checkMessage,probeFailure}=require('./force-ipv6.cjs');
const {loadForceConfig,protectedPath,exits}=require('./force-ipv6-config.cjs');

const run=promisify(execFile);
const SYSTEM=path.join(process.env.SystemRoot||'C:\\Windows','System32');
const POWERSHELL=path.join(SYSTEM,'WindowsPowerShell','v1.0','powershell.exe');
const KEYGEN=path.join(SYSTEM,'OpenSSH','ssh-keygen.exe');
const CURL=path.join(SYSTEM,'curl.exe');
const TUN_DEVICE='USTBConnectV4';
const SERVICE=path.join(__dirname,'..','service');
const bundledAssets=path.join(process.resourcesPath||path.dirname(SERVICE),'windows-relay');
const ASSETS=fs.existsSync(bundledAssets)?bundledAssets:path.join(SERVICE,'windows-relay');
const HASHES={
  'mihomo.exe':'a4fbf2b8bc2b5416ce2d0d392ac59f2e0a234ea4fcf635b66bd21e62ea9641b9',
  'wintun.dll':'e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce',
};
const sha256=value=>createHash('sha256').update(value).digest('hex');
const encode=value=>Buffer.from(value,'utf16le').toString('base64');

function windowsConfiguration(config,privateKey,{tun=true,port=TUN_PORT}={}){
  const profile=configuration(config,tun,port);
  profile.tun.device=TUN_DEVICE;
  // On Windows, strict-route can block the physical path to excluded campus addresses.
  profile.tun['strict-route']=false;
  profile.tun['dns-mode']='native';
  profile.proxies[0]={
    name:profile.proxies[0].name,type:'ssh',server:config.host,port:config.sshPort,
    username:config.username,'private-key':privateKey,'host-key':[config.hostKey],
    'host-key-algorithms':['ssh-ed25519'],
  };
  return profile;
}

function reachable(host,port){
  return new Promise(resolve=>{
    const socket=net.createConnection({host,port});
    const finish=ok=>{socket.destroy();resolve(ok);};
    socket.setTimeout(900,()=>finish(false));
    socket.once('error',()=>finish(false));
    socket.once('connect',()=>finish(true));
  });
}

function psArguments(script){return ['-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand',encode(script)];}

async function tunnelReady(config){
  const {stdout}=await run(POWERSHELL,psArguments(`
$adapter=Get-NetAdapter -Name '${TUN_DEVICE}' -ErrorAction SilentlyContinue
if ($adapter.Status -eq 'Up') {
    $routes=@('${config.routeProbe4}','${config.routeProbe6}' | ForEach-Object {
        Find-NetRoute -RemoteIPAddress $_ -ErrorAction SilentlyContinue | Where-Object DestinationPrefix | Select-Object -First 1
    })
    if ($routes.Count -eq 2 -and -not ($routes | Where-Object InterfaceIndex -ne $adapter.ifIndex)) { 'ready' }
}
`),{timeout:6000,windowsHide:true});
  return stdout.trim()==='ready';
}

async function preflight(config){
  const {stdout}=await run(POWERSHELL,psArguments(`
$p=Get-ItemProperty 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings'
if ($p.ProxyEnable -eq 1 -or $p.AutoConfigURL) { 'active' }
$tunnel=@(Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and
    (($_.Name + ' ' + $_.InterfaceDescription) -match 'wintun|mihomo|clash|wireguard|ustbconnect') })
$defaultRoutes=Get-NetRoute -ErrorAction Stop | Where-Object {
    $_.DestinationPrefix -in @('0.0.0.0/0','0.0.0.0/1','128.0.0.0/1','::/0','::/1','8000::/1') }
if ($defaultRoutes | Where-Object { $_.InterfaceIndex -in $tunnel.ifIndex }) { 'tunnel' }
`),{timeout:6000,windowsHide:true});
  const flags=stdout.trim().split(/\s+/);
  if(flags.includes('active'))throw new Error('请先关闭其他客户端的 Windows 系统代理或自动配置脚本。');
  if(flags.includes('tunnel'))throw new Error('发现正在使用的其他 TUN 默认路由，请先关闭后再试。');
  if(await reachable('127.0.0.1',TUN_PORT))throw new Error('强制 IPv6 本机端口已被占用。');
  if(!(await reachable(config.host,config.sshPort)))throw new Error('当前网络无法通过原生 IPv6 连接 SSH 出口。');
}

async function probe({family,host,expected}){
  const result={family,ok:false};
  try{
    const {stdout}=await run(CURL,['-q',`-${family}`,'--noproxy','*','--connect-timeout','5','--max-time','10','-fsS',`https://${host}/`],
      {timeout:11500,windowsHide:true,maxBuffer:4096});
    const actual=stdout.trim();
    const normalize=address=>family===6?new URL(`http://[${address}]`).hostname:address;
    if(net.isIP(actual)!==family||normalize(actual)!==normalize(expected))result.reason='出口地址与配置不符';
    else {result.ok=true;result.address=actual;}
  }catch(error){result.reason=probeFailure(error);}
  return result;
}

function launchSupervisor(profile){
  const payload={profile,profileHash:sha256(fs.readFileSync(profile)),assets:ASSETS,hashes:HASHES,parentPid:process.pid};
  const supervisor=fs.readFileSync(path.join(SERVICE,'force-ipv6-windows.ps1'),'utf8');
  const data=Buffer.from(JSON.stringify(payload)).toString('base64');
  const command=encode(`$data=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('${data}'))|ConvertFrom-Json\n${supervisor}`);
  const launch=`$ErrorActionPreference='Stop'; $p=Start-Process -FilePath (Join-Path $PSHOME powershell.exe) -Verb RunAs -WindowStyle Hidden -PassThru -Wait -ArgumentList '-NoLogo -NoProfile -NonInteractive -EncodedCommand ${command}'; exit $p.ExitCode`;
  return run(POWERSHELL,psArguments(launch),{windowsHide:true,maxBuffer:4096});
}

class WindowsForceIPv6 {
  constructor({root,ops={}}){
    this.supported=true;
    this.phase='off';
    this.error='';
    this.root=root;
    this.ops={load:loadForceConfig,check:protectedPath,run,coreReady:()=>Object.keys(HASHES).every(name=>fs.existsSync(path.join(ASSETS,name))),
      keygenReady:()=>fs.existsSync(KEYGEN),preflight,reachable,tunnelReady,delay,launchSupervisor,probe,...ops};
    this.refresh();
  }
  refresh(){
    try{this.config=this.ops.load(this.root,'dualStack','win32');this.configError=this.config.keyReady?'':'缺少出口 SSH 私钥。';}
    catch(error){this.config=null;this.configError=error.message;}
  }
  snapshot(){
    const coreReady=this.ops.coreReady();
    const keyReady=this.config?.keyReady===true;
    return {supported:true,phase:this.phase,error:this.error,exit:'dualStack',exitName:exits.dualStack,
      available:coreReady&&keyReady,canPrepareKey:Boolean(this.config)&&this.ops.keygenReady(),keyReady,
      canStop:Boolean(this.starting||this.execution||this.lease),
      configurationMessage:this.configError||(!coreReady?'缺少 Windows 转发组件，请安装包含已校验组件的构建。':'')};
  }
  async prepareKey(){
    if(this.starting||this.stopping||this.execution||this.lease||this.phase==='on')throw new Error('请先关闭强制 IPv6。');
    if(this.keyPreparation)return this.keyPreparation;
    this.refresh();
    if(!this.config)throw new Error(this.configError);
    this.keyPreparation=this.prepareIdentity(this.config);
    try{return await this.keyPreparation;}finally{this.keyPreparation=null;this.refresh();}
  }
  async prepareIdentity(config){
    if(!this.ops.keygenReady())throw new Error('请先启用 Windows 的 OpenSSH 客户端。');
    if(!config.keyReady){
      if(fs.lstatSync(config.identity+'.pub',{throwIfNoEntry:false}))throw new Error('公钥已存在但私钥缺失，请先核对原密钥。');
      await this.ops.run(KEYGEN,['-q','-t','ed25519','-N','','-C','ustb-connect-windows','-f',config.identity],
        {timeout:15000,windowsHide:true});
    }
    this.ops.check(config.identity,false,'win32');
    const {stdout}=await this.ops.run(KEYGEN,['-y','-f',config.identity],{timeout:5000,windowsHide:true});
    const key=stdout.trim();
    if(!/^ssh-ed25519 [A-Za-z0-9+/]{68}(?: [^\r\n]*)?$/.test(key))throw new Error('SSH 公钥格式无效。');
    return key;
  }
  select(exit){
    if(exit!=='dualStack')throw new Error('Windows 版仅支持双栈 SSH 出口。');
    if(!this.starting&&!this.stopping&&!this.execution&&this.phase!=='on')this.refresh();
  }
  checkStarting(){if(this.phase!=='starting')throw new Error('已取消启动。');}
  async start(){
    if(this.phase==='on')return;
    if(this.starting||this.stopping||this.execution||this.lease||this.keyPreparation)throw new Error('正在切换强制 IPv6，请稍候。');
    this.refresh();
    if(!this.snapshot().available)throw new Error(this.snapshot().configurationMessage);
    this.phase='starting';
    this.error='';
    const task=this.startTunnel(this.config);
    this.starting=task;
    try{await task;}finally{this.starting=null;}
  }
  async startTunnel(config){
    try{
      await this.ops.preflight(config);
      this.checkStarting();
      this.ops.check(config.identity,false,'win32');
      this.lease=fs.mkdtempSync(path.join(config.folder,'run-'));
      const profile=path.join(this.lease,'config.json');
      fs.writeFileSync(profile,JSON.stringify(windowsConfiguration(config,fs.readFileSync(config.identity,'utf8'))),{flag:'wx',mode:0o600});
      const execution=this.ops.launchSupervisor(profile);
      this.execution=execution;
      let ended=false;
      const exited=()=>{
        ended=true;
        if(this.execution===execution)this.execution=null;
        if(this.phase==='on'){this.release();this.phase='error';this.error='Windows 转发进程已退出。';}
      };
      execution.then(exited,exited);
      const deadline=Date.now()+90000;
      let ready=false;
      while(this.phase==='starting'&&!ended&&Date.now()<deadline){
        if(await this.ops.reachable('127.0.0.1',TUN_PORT)&&await this.ops.tunnelReady(config)){ready=true;break;}
        await this.ops.delay(500);
      }
      this.checkStarting();
      if(ended||!ready)throw new Error('Windows TUN 未就绪：未检测到已启用的虚拟网卡和双栈路由。');
      await this.verify();
      this.checkStarting();
      if(ended)throw new Error('Windows 转发进程已退出。');
      this.phase='on';
    }catch(error){
      const released=this.release();
      if(this.phase!=='stopping'){
        this.phase='error';this.error=released?error.message:'无法释放转发租约，请重试关闭。';
      }
      throw error;
    }
  }
  async verify(){
    let results;
    const targets=exitTargets(this.config),execution=this.execution;
    for(let attempt=0;attempt<3;attempt++){
      if(attempt)await this.ops.delay(700);
      if(!['starting','on'].includes(this.phase))throw new Error('已取消检测。');
      results=await Promise.all(targets.map(this.ops.probe));
      if(!['starting','on'].includes(this.phase)||this.execution!==execution)throw new Error('已取消检测。');
      if(results.every(result=>result.ok)){this.error='';return results;}
    }
    this.error=`出口验收：${checkMessage(results)}。`;
    throw new Error(this.error);
  }
  release(){
    if(this.lease){
      try{fs.rmSync(this.lease,{recursive:true,force:true,maxRetries:3,retryDelay:100});this.lease=null;}
      catch{return false;}
    }
    return true;
  }
  async stop(){
    if(this.stopping)return this.stopping;
    this.phase='stopping';
    const task=(async()=>{
      if(!this.release()){
        this.phase='error';this.error='无法释放转发租约，请重试关闭。';
        throw new Error(this.error);
      }
      await this.starting?.catch(()=>{});
      for(let i=0;this.execution&&i<25;i++)await this.ops.delay(300);
      if(this.execution){
        this.phase='error';this.error='Windows TUN 正在退出，请稍后复查。';
        throw new Error(this.error);
      }
      this.phase='off';this.error='';
    })();
    this.stopping=task;
    try{await task;}finally{this.stopping=null;}
  }
}

module.exports={WindowsForceIPv6,windowsConfiguration,launchSupervisor,preflight,HASHES};
