'use strict';
const {execFile,spawn}=require('node:child_process');
const dns=require('node:dns').promises;
const fs=require('node:fs');
const net=require('node:net');
const os=require('node:os');
const path=require('node:path');
const {promisify}=require('node:util');
const {loadForceConfig,exits}=require('./force-ipv6-config.cjs');
const {PUBLIC_MV6_ENDPOINTS}=require('./protocol.cjs');

const run=promisify(execFile);
const CORE='/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo';
const CORE_REQUIREMENT='anchor apple generic and certificate leaf[subject.OU] = "JPH3Z7PPBB"';
const SSH_SOCKS_PORT=17927;
const CONNECT_PORT=17929;
const TUN_PORT=17928;
const PROXY_ARGS={
  dualStack:['--proxy',`socks5://127.0.0.1:${SSH_SOCKS_PORT}`,'--noproxy',''],
  connect:['--proxy',`http://127.0.0.1:${CONNECT_PORT}`,'--noproxy',''],
};
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const quote=s=>"'"+String(s).replace(/'/g,"'\''")+"'";
const LOCAL=[
  '10.0.0.0/8','100.64.0.0/10','127.0.0.0/8','169.254.0.0/16','172.16.0.0/12','192.168.0.0/16',
  '202.204.48.0/20','::1/128','fc00::/7','fe80::/10','ff00::/8',
  ...Object.values(PUBLIC_MV6_ENDPOINTS).map(address=>address+'/128'),
];

function exitTargets(config){
  return config.exit==='connect'?[{family:4,host:'myip.ipip.net',expected:config.expected4}]:[
    {family:4,host:'api4.ipify.org',expected:config.expected4},
    {family:6,host:'v6.ident.me',expected:config.expected6},
  ];
}

function configuration(config,tun=true,port=TUN_PORT){
  const ipv4Only=config.exit==='connect';
  const proxy=ipv4Only?'ipv4-connect':'dual-stack-ssh';
  const resolver=config.resolver;
  const direct=[...new Set([...LOCAL,`${config.host}/128`,...config.direct.cidrs])];
  const suffixes=[...new Set(['ustb.edu.cn','local',...config.direct.suffixes])];
  const domains=[...new Set(['api6.ipify.org',...config.direct.domains])];
  return {
    'mixed-port':port,'bind-address':'127.0.0.1','allow-lan':false,
    ipv6:true,mode:'rule','log-level':'warning',
    tun:{
      enable:tun,stack:'gvisor','auto-route':true,'auto-detect-interface':true,
      'strict-route':true,'inet4-address':['198.18.0.1/30'],'inet6-address':['fdfe:dcba:9876::1/126'],
      'route-exclude-address':direct,'dns-hijack':['any:53','tcp://any:53'],
    },
    // Recover the hostname when TUN receives a numeric HTTPS destination.
    sniffer:{
      enable:true,'parse-pure-ip':true,'override-destination':false,
      sniff:{HTTP:{ports:[80]},TLS:{ports:[443]}},
    },
    dns:{
      enable:true,ipv6:true,'enhanced-mode':'redir-host',
      'default-nameserver':[resolver],
      nameserver:[`https://${resolver}/dns-query#${proxy}`],
      'nameserver-policy':Object.fromEntries([
        ...suffixes.map(domain=>[`+.${domain}`,'system']),
        ...domains.map(domain=>[domain,'system']),
      ]),
    },
    proxies:[{name:proxy,type:ipv4Only?'http':'socks5',server:'127.0.0.1',port:ipv4Only?CONNECT_PORT:SSH_SOCKS_PORT,udp:false}],
    rules:[
      ...suffixes.map(domain=>`DOMAIN-SUFFIX,${domain},DIRECT`),
      ...domains.map(domain=>`DOMAIN,${domain},DIRECT`),
      ...direct.map(cidr=>`${cidr.includes(':')?'IP-CIDR6':'IP-CIDR'},${cidr},DIRECT,no-resolve`),
      ...(ipv4Only?['IP-CIDR6,::/0,REJECT,no-resolve']:[]),
      'NETWORK,UDP,REJECT',
      `MATCH,${proxy}`,
    ],
  };
}

function portOpen(port){
  return new Promise(resolve=>{
    const socket=net.createConnection({host:'127.0.0.1',port});
    const finish=value=>{socket.destroy();resolve(value);};
    socket.setTimeout(700,()=>finish(false));
    socket.once('error',()=>finish(false));
    socket.once('connect',()=>finish(true));
  });
}

async function preflight(config){
  const {stdout}=await run('/usr/sbin/scutil',['--proxy'],{timeout:5000});
  if(/^\s*(HTTPEnable|HTTPSEnable|SOCKSEnable|ProxyAutoConfigEnable|ProxyAutoDiscoveryEnable)\s*:\s*1\s*$/m.test(stdout)){
    throw new Error('请先关闭 Clash Verge 等工具的系统代理，再开启强制 IPv6。');
  }
  for(const [family,ip] of [['-inet','1.1.1.1'],['-inet6',config.host]]){
    let route;
    try{({stdout:route}=await run('/sbin/route',['-n','get',family,ip],{timeout:5000}));}
    catch{throw new Error('无法确认到所选出口的原生 IPv6 路由，请检查校园网连接。');}
    const iface=route.match(/^\s*interface:\s*(\S+)/m)?.[1];
    if(!iface||/^(utun|tun|tap|ppp|ipsec)/.test(iface))throw new Error('发现已有 VPN 或 TUN 路由，请先在原客户端关闭 TUN。');
  }
}

function privilegedCommand(lease,pid,config){
  const payload=Buffer.from(JSON.stringify(configuration(config)),'utf8').toString('base64');
  return `set -eu
umask 077
lease=${quote(lease)}
parent=${pid}
stage=$(/usr/bin/mktemp -d /private/tmp/ustb-force-ipv6.XXXXXXXX)
child=
networksetup=/usr/sbin/networksetup
service=
proxy_changed=0
value() { /usr/bin/sed -n "s/^$2: //p" "$1"; }
proxy_get() {
  case "$1" in http) "$networksetup" -getwebproxy "$service";;
    https) "$networksetup" -getsecurewebproxy "$service";;
    socks) "$networksetup" -getsocksfirewallproxy "$service";; esac
}
proxy_set() {
  case "$1" in http) "$networksetup" -setwebproxy "$service" "$2" "$3" off;;
    https) "$networksetup" -setsecurewebproxy "$service" "$2" "$3" off;;
    socks) "$networksetup" -setsocksfirewallproxy "$service" "$2" "$3" off;; esac
}
proxy_enable() {
  case "$1" in http) "$networksetup" -setwebproxystate "$service" "$2";;
    https) "$networksetup" -setsecurewebproxystate "$service" "$2";;
    socks) "$networksetup" -setsocksfirewallproxystate "$service" "$2";; esac
}
restore_proxies() {
  test "$proxy_changed" = 1 || return 0
  for kind in http https socks; do
    proxy_get "$kind" >"$stage/$kind.current" || continue
    current_server=$(value "$stage/$kind.current" Server)
    current_port=$(value "$stage/$kind.current" Port)
    # Preserve a later change made by the user or another network tool.
    if test "$current_server" = 127.0.0.1 && test "$current_port" = ${TUN_PORT}; then
      proxy_set "$kind" "$(value "$stage/$kind.before" Server)" "$(value "$stage/$kind.before" Port)" || continue
      case "$(value "$stage/$kind.before" Enabled)" in Yes) proxy_enable "$kind" on;; No) proxy_enable "$kind" off;; esac
    fi
  done
}
cleanup() {
  restore_proxies || true
  if [ -n "$child" ]; then
    kill "$child" 2>/dev/null || true
    for count in 1 2 3; do kill -0 "$child" 2>/dev/null || break; /bin/sleep 1; done
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  /bin/rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 0' HUP INT TERM
test -f "$lease" || exit 0
/bin/cp ${quote(CORE)} "$stage/mihomo"
/bin/chmod 700 "$stage/mihomo"
/usr/bin/codesign --verify --strict -R=${quote(CORE_REQUIREMENT)} "$stage/mihomo"
printf '%s' ${quote(payload)} | /usr/bin/base64 -D > "$stage/config.json"
if ! "$stage/mihomo" -t -d "$stage" -f "$stage/config.json" >/dev/null 2>&1; then
  echo USTB_FORCE6_CONFIG >&2
  exit 22
fi
test -f "$lease" || exit 0
# HTTP/SOCKS system proxies pass browser hostnames to the tunnel, avoiding
# poisoned OS DNS while preserving the existing campus and tailnet resolvers.
iface=$(/sbin/route -n get -inet6 ${quote(config.host)} | /usr/bin/awk '/interface:/ {print $2}')
service=$("$networksetup" -listnetworkserviceorder | /usr/bin/awk -v dev="$iface" '
  /^\\([0-9]+\\) / {name=$0; sub(/^\\([0-9]+\\) /,"",name)}
  index($0,"Device: " dev ")") {print name}
')
test -n "$service" && test "$(printf '%s\\n' "$service" | /usr/bin/wc -l | tr -d ' ')" = 1 || { echo USTB_FORCE6_PROXY_SERVICE >&2; exit 24; }
for kind in http https socks; do
  proxy_get "$kind" >"$stage/$kind.before"
  test "$(value "$stage/$kind.before" Enabled)" = No || { echo USTB_FORCE6_PROXY_CONFLICT >&2; exit 24; }
  server=$(value "$stage/$kind.before" Server)
  port=$(value "$stage/$kind.before" Port)
  auth=$(value "$stage/$kind.before" 'Authenticated Proxy Enabled')
  # This local build can restore the existing configured, unauthenticated proxies.
  test -n "$server" && test "$port" -ge 1 && test "$port" -le 65535 && test "$auth" = 0 || { echo USTB_FORCE6_PROXY_SNAPSHOT >&2; exit 24; }
done
"$stage/mihomo" -d "$stage" -f "$stage/config.json" >"$stage/core.log" 2>&1 &
child=$!
for count in 1 2 3 4 5 6 7 8 9 10; do
  /usr/bin/nc -z -G 1 127.0.0.1 ${TUN_PORT} >/dev/null 2>&1 && break
  kill -0 "$child" 2>/dev/null || break
  /bin/sleep 1
done
if ! /usr/bin/nc -z -G 1 127.0.0.1 ${TUN_PORT} >/dev/null 2>&1; then
  echo USTB_FORCE6_CORE_EXIT >&2
  exit 23
fi
test -f "$lease" || exit 0
proxy_changed=1
for kind in http https socks; do
  proxy_set "$kind" 127.0.0.1 ${TUN_PORT}
  proxy_enable "$kind" on
done
while test -f "$lease" && kill -0 "$parent" 2>/dev/null && kill -0 "$child" 2>/dev/null; do /bin/sleep 1; done
if test -f "$lease" && kill -0 "$parent" 2>/dev/null; then
  if /usr/bin/grep -Eqi 'permission denied|operation not permitted' "$stage/core.log"; then
    echo USTB_FORCE6_TUN_PERMISSION >&2
  else
    echo USTB_FORCE6_CORE_EXIT >&2
  fi
  exit 23
fi
`;
}

function probeFailure(error){
  return {6:'解析失败',7:'无法建立连接',28:'连接超时',35:'TLS 握手失败',60:'证书验证失败'}[error.code]||
    (error.killed?'探测超时':'探测失败');
}

async function prepareExitTargets(config){
  const targets=exitTargets(config);
  if(config.exit==='connect'){
    const {address}=await dns.lookup(targets[0].host,{family:4});
    return [{...targets[0],address}];
  }
  return Promise.all(targets.map(async target=>{
    const type=target.family===4?'A':'AAAA';
    try{
      // Resolve through the SSH exit before TUN starts, independently of campus DNS.
      const {stdout}=await run('/usr/bin/curl',['-q',...PROXY_ARGS.dualStack,'--connect-timeout','4','--max-time','7','-fsS',
        '-H','accept: application/dns-json',`https://${config.resolver}/dns-query?name=${target.host}&type=${type}`],
      {timeout:8000,maxBuffer:8192});
      const answer=JSON.parse(stdout);
      const address=answer.Status===0&&answer.Answer?.find(({data})=>
        typeof data==='string'&&net.isIP(data)===target.family&&!/^::ffff:/i.test(data))?.data;
      if(address)return {...target,address};
    }catch{}
    throw new Error(`未能通过 SSH 代理取得 IPv${target.family} 验收地址，TUN 尚未开启。`);
  }));
}

async function exitProbe(target,viaProxy,exit){
  const {family,host,address,expected}=target;
  const result={family,ok:false};
  if(!viaProxy){
    try{
      const {stdout}=await run('/sbin/route',['-n','get',`-inet${family===6?'6':''}`,address],{timeout:2500});
      result.interface=stdout.match(/^\s*interface:\s*(\S+)/m)?.[1];
    }catch{}
  }
  const destination=family===6?`[${address}]`:address;
  const transport=viaProxy?PROXY_ARGS[exit]:[`-${family}`,'--noproxy','*'];
  try{
    const {stdout}=await run('/usr/bin/curl',['-q',...transport,'--resolve',`${host}:443:${destination}`,
      '--connect-timeout','4','--max-time','7','-fsS','-w','\n%{remote_ip}',`https://${host}/`],
    {timeout:8000,maxBuffer:4096});
    const lines=stdout.trim().split(/\n/);
    const peer=lines.pop().trim();
    const body=lines.join(' ').trim();
    const actual=exit==='connect'?body.match(/(?:\d{1,3}\.){3}\d{1,3}/)?.[0]:body;
    if(!viaProxy&&(net.isIP(peer)!==family||/^::ffff:/i.test(peer)))result.reason='实际连接的地址族不符';
    else if(net.isIP(actual)!==family||(expected&&(family===6?new URL(`http://[${actual}]`).hostname!==new URL(`http://[${expected}]`).hostname:actual!==expected)))result.reason='出口地址与预检不符';
    else {result.ok=true;result.address=actual;}
  }catch(error){
    result.reason=probeFailure(error);
  }
  return result;
}

function checkMessage(results){
  return results.map(({family,ok,reason,interface:iface})=>
    `IPv${family} ${ok?'通过':reason}${iface?`（${iface}）`:''}`).join('，');
}

function launchError(error){
  const diagnostic=String(error?.stderr||'');
  if(/-128\b/.test(diagnostic))return 'macOS 管理员授权已取消。';
  if(diagnostic.includes('USTB_FORCE6_CONFIG'))return 'Mihomo 未通过 TUN 配置检查。';
  if(diagnostic.includes('USTB_FORCE6_PROXY_SERVICE'))return '未能定位当前物理网络服务，浏览器代理没有改动。';
  if(diagnostic.includes('USTB_FORCE6_PROXY_CONFLICT'))return '系统代理已被其他工具开启，请先关闭后再试。';
  if(diagnostic.includes('USTB_FORCE6_PROXY_SNAPSHOT'))return '当前系统代理设置无法安全保存和恢复。';
  if(diagnostic.includes('USTB_FORCE6_TUN_PERMISSION'))return 'macOS 拒绝了内核的 TUN 权限。';
  if(diagnostic.includes('USTB_FORCE6_CORE_EXIT'))return 'Mihomo 退出，TUN 没有启动。';
  return '管理员授权未完成，或 TUN 启动进程退出。';
}

function sshArguments(config, knownHosts) {
  const forward=config.exit==='connect'
    ? ['-L',`127.0.0.1:${CONNECT_PORT}:127.0.0.1:${config.remotePort}`]
    : ['-D',`127.0.0.1:${SSH_SOCKS_PORT}`];
  return ['-F','/dev/null','-6','-NT','-i',config.identity,
    '-o','BatchMode=yes','-o','IdentitiesOnly=yes','-o','IdentityAgent=none',
    '-o','StrictHostKeyChecking=yes','-o','GlobalKnownHostsFile=/dev/null',
    '-o',`UserKnownHostsFile=${JSON.stringify(knownHosts)}`,'-o','HostKeyAlgorithms=ssh-ed25519','-o','UpdateHostKeys=no',
    '-o','ConnectTimeout=6','-o','ExitOnForwardFailure=yes','-o','ServerAliveInterval=15','-o','ServerAliveCountMax=2',
    ...forward,'-p',String(config.sshPort),'-l',config.username,'--',config.host];
}
function launch(lease,config){
  return run('/usr/bin/osascript',['-e','on run argv','-e','do shell script (item 1 of argv) with administrator privileges',
    '-e','end run',privilegedCommand(lease,process.pid,config)],{maxBuffer:4096});
}

class ForceIPv6 {
  constructor({root,platform=process.platform,ops={}}={}){
    this.supported=platform==='darwin';
    this.root=root;
    this.platform=platform;
    this.phase='off';
    this.error='';
    this.exit='dualStack';
    this.ops={load:loadForceConfig,coreReady:()=>fs.existsSync(CORE),preflight,portOpen,spawn,delay,prepareExitTargets,exitProbe,launch,...ops};
    if(this.supported)this.refresh();
  }
  refresh(){
    try{this.config=this.ops.load(this.root,this.exit,this.platform);this.configError=this.config.keyReady?'':'缺少出口 SSH 私钥。';}
    catch(error){this.config=null;this.configError=error.message;}
  }
  select(exit){
    if(!Object.hasOwn(exits,exit))throw new Error('未知出口。');
    if(this.starting||this.stopping||this.execution||this.lease||this.phase==='on')throw new Error('请先关闭当前出口。');
    this.exit=exit;this.error='';this.phase='off';this.refresh();
  }
  snapshot(){
    const coreReady=this.supported&&this.ops.coreReady();
    return {supported:this.supported,phase:this.phase,error:this.error,exit:this.exit,exitName:exits[this.exit],
      available:coreReady&&this.config?.keyReady===true,canStop:Boolean(this.starting||this.execution||this.lease),
      configurationMessage:this.configError||(!coreReady&&this.supported?'未找到受签名验证的 Clash Verge 内核。':'')};
  }
  async openTunnel(config){
    const port=config.exit==='connect'?CONNECT_PORT:SSH_SOCKS_PORT;
    if(await this.ops.portOpen(port))throw new Error('出口本机转发端口已被占用。');
    this.checkStarting();
    const knownHosts=path.join(this.lease,'known_hosts');
    const host=config.sshPort===22?config.host:`[${config.host}]:${config.sshPort}`;
    fs.writeFileSync(knownHosts,`${host} ${config.hostKey}\n`,{mode:0o600,flag:'wx'});
    const child=this.ops.spawn('/usr/bin/ssh',sshArguments(config,knownHosts),{stdio:'ignore'});
    this.tunnel=child;
    let failed=false;
    child.once('error',()=>{failed=true;});
    for(let i=0;i<30&&!failed&&child.exitCode===null&&this.tunnel===child;i++){
      if(await this.ops.portOpen(port)&&!failed&&child.exitCode===null)return;
      await this.ops.delay(300);
    }
    throw new Error('SSH 转发无法建立，请检查原生 IPv6、私钥和固定主机密钥。');
  }
  checkStarting(){if(this.phase!=='starting')throw new Error('已取消启动。');}
  async start(){
    if(!this.supported)throw new Error('当前环境不支持强制 IPv6。');
    if(this.phase==='on')return;
    if(this.starting||this.stopping||this.execution||this.lease)throw new Error('正在切换强制 IPv6，请稍候。');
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
      if(await this.ops.portOpen(TUN_PORT))throw new Error('强制 IPv6 本机端口已被占用。');
      this.checkStarting();
      this.lease=fs.mkdtempSync(path.join(os.tmpdir(),'ustb-force6-'));
      await this.openTunnel(config);
      this.checkStarting();
      this.probeTargets=await this.ops.prepareExitTargets(config);
      const upstream=await Promise.all(this.probeTargets.map(target=>this.ops.exitProbe(target,true,config.exit)));
      if(config.exit==='connect'&&upstream[0].ok)this.probeTargets[0].expected=upstream[0].address;
      if(upstream.some(result=>!result.ok))throw new Error(`SSH 代理预检：${checkMessage(upstream)}。TUN 尚未开启。`);
      this.checkStarting();
      const lease=path.join(this.lease,'active');
      fs.writeFileSync(lease,'',{mode:0o600});
      const execution=this.ops.launch(lease,config);
      this.execution=execution;
      let ended='';
      execution.then(()=>{ended='TUN 启动进程已退出。';},error=>{ended=launchError(error);}).then(()=>{
        if(this.execution===execution)this.execution=null;
        if(this.phase==='on'){this.release();this.phase='error';this.error=ended;}
      });
      const deadline=Date.now()+120000;
      while(this.phase==='starting'&&!ended&&Date.now()<deadline&&!(await this.ops.portOpen(TUN_PORT)))await this.ops.delay(300);
      this.checkStarting();
      if(ended)throw new Error(ended);
      if(!(await this.ops.portOpen(TUN_PORT))){
        execution.child?.kill();
        throw new Error('等待管理员授权或 TUN 启动超时。');
      }
      await this.verify();
      this.checkStarting();
      if(ended)throw new Error(ended);
      this.phase='on';
      const tunnel=this.tunnel;
      this.watch=setInterval(async()=>{
        if((tunnel.exitCode!==null||tunnel.signalCode||!(await this.ops.portOpen(TUN_PORT)))&&this.phase==='on'&&this.tunnel===tunnel){
          this.release();this.phase='error';this.error='TUN 或 SSH 已退出，请检查网络后重新开启。';
        }
      },3000);
      this.watch.unref();
    }catch(error){
      const released=this.release();
      if(this.phase!=='stopping'){
        this.phase='error';this.error=released?error.message:'无法释放转发租约，请重试关闭。';
      }
      throw error;
    }
  }
  async verify(){
    const tunnel=this.tunnel;
    let results;
    for(let attempt=0;attempt<3;attempt++){
      if(attempt)await this.ops.delay(650);
      if(!['starting','on'].includes(this.phase))throw new Error('已取消检测。');
      results=await Promise.all(this.probeTargets.map(target=>this.ops.exitProbe(target,false,this.exit)));
      if(!['starting','on'].includes(this.phase)||this.tunnel!==tunnel)throw new Error('已取消检测。');
      if(results.every(result=>result.ok)){this.error='';return;}
    }
    this.error=`出口验收：${checkMessage(results)}。`;
    throw new Error(this.error);
  }
  release(){
    clearInterval(this.watch);this.watch=null;
    if(this.tunnel){this.tunnel.kill();this.tunnel=null;}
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
      for(let i=0;this.execution&&i<30;i++)await this.ops.delay(300);
      if(this.execution){
        this.phase='error';this.error='正在等 TUN 退出，请稍后复查。';
        throw new Error(this.error);
      }
      this.phase='off';this.error='';
    })();
    this.stopping=task;
    try{await task;}finally{this.stopping=null;}
  }
}

module.exports={ForceIPv6,configuration,privilegedCommand,sshArguments,TUN_PORT,exitTargets,checkMessage,probeFailure};
