'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {spawn,spawnSync}=require('node:child_process');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {once}=require('node:events');
const {setTimeout:delay}=require('node:timers/promises');
const {ForceIPv6,configuration,privilegedCommand}=require('../src/force-ipv6.cjs');

const {loadForceConfig}=require('../src/force-ipv6-config.cjs');
const {sshArguments}=require('../src/force-ipv6.cjs');
const example=require('../examples/force-ipv6.example.json');
const config={...example.exits.dualStack,exit:'dualStack',direct:example.direct,identity:'/fixture/id_ed25519',keyReady:true};

test('the tunnel keeps its IPv6 transport and campus control addresses on the physical path',()=>{
  const profile=configuration(config);
  const exceptions=profile.tun['route-exclude-address'];
  for(const cidr of ['2001:db8:10::1/128','202.204.48.0/20','192.0.2.128/25','2001:db8:30::/48']){
    assert.ok(exceptions.includes(cidr));
    assert.ok(profile.rules.includes(`${cidr.includes(':')?'IP-CIDR6':'IP-CIDR'},${cidr},DIRECT,no-resolve`));
  }
  assert.ok(profile.tun['inet6-address'].length);
  assert.deepEqual(profile.rules.slice(-2),['NETWORK,UDP,REJECT','MATCH,dual-stack-ssh']);
  assert.equal(profile['allow-lan'],false);
});

test('configured campus resources have direct routes and local DNS for both exit modes',()=>{
  for(const exit of ['dualStack','connect']){
    const profile=configuration({...example.exits[exit],exit,direct:example.direct});
    for(const suffix of ['ustb.edu.cn','journals.example.org']){
      assert.ok(profile.rules.includes(`DOMAIN-SUFFIX,${suffix},DIRECT`));
      assert.equal(profile.dns['nameserver-policy'][`+.${suffix}`],'system');
    }
    assert.ok(profile.rules.includes('DOMAIN,library.example.org,DIRECT'));
    assert.equal(profile.dns['nameserver-policy']['library.example.org'],'system');
    assert.equal(profile.dns['nameserver-policy']['public.example.net'],undefined);
    assert.equal(profile.rules.at(-1),exit==='connect'?'MATCH,ipv4-connect':'MATCH,dual-stack-ssh');
    if(exit==='connect'){
      assert.equal(profile.proxies[0].type,'http');
      assert.ok(profile.rules.includes('IP-CIDR6,::/0,REJECT,no-resolve'));
    }
  }
});

test('the privileged launch command parses safely and preview cannot activate it',async()=>{
  const script=privilegedCommand("/tmp/test user’s 'lease'/active",1234,config);
  if(process.platform!=='win32')assert.equal(spawnSync('/bin/sh',['-n'],{input:script}).status,0);
  const preview=new ForceIPv6({platform:'preview'});
  await assert.rejects(preview.start());
  assert.equal(preview.snapshot().phase,'off');
});

test('the launcher stays attached until the app releases its TUN lease',{skip:process.platform==='win32'},async()=>{
  const temp=fs.mkdtempSync(path.join(os.tmpdir(),'ustb-force6-supervisor-test-'));
  const core=path.join(temp,'core');
  const lease=path.join(temp,'lease');
  const ready=path.join(temp,'ready');
  const settings=path.join(temp,'settings.json');
  const setup=path.join(temp,'networksetup');
  const route=path.join(temp,'route');
  const nc=path.join(temp,'nc');
  const initial=Object.fromEntries(['http','https','socks'].map(name=>
    [name,{enabled:'No',server:'127.0.0.1',port:'7897'}]));
  fs.writeFileSync(settings,JSON.stringify(initial));
  fs.writeFileSync(setup,`#!${process.execPath}
const fs=require('node:fs'),file=process.env.FORCE6_TEST_SETTINGS;
const [action,service,...args]=process.argv.slice(2);
if(action==='-listnetworkserviceorder'){
  console.log('(1) Wi-Fi\\n(Hardware Port: Wi-Fi, Device: en0)');
  process.exit(0);
}
if(service!=='Wi-Fi')process.exit(4);
const keys={
  '-getwebproxy':'http','-getsecurewebproxy':'https','-getsocksfirewallproxy':'socks',
  '-setwebproxy':'http','-setsecurewebproxy':'https','-setsocksfirewallproxy':'socks',
  '-setwebproxystate':'http','-setsecurewebproxystate':'https','-setsocksfirewallproxystate':'socks',
};
const data=JSON.parse(fs.readFileSync(file)),row=data[keys[action]];
if(!row)process.exit(5);
if(action.startsWith('-get')){
  console.log('Enabled: '+row.enabled+'\\nServer: '+row.server+'\\nPort: '+row.port+'\\nAuthenticated Proxy Enabled: 0');
}else{
  if(action.endsWith('state'))row.enabled=args[0]==='on'?'Yes':'No';
  else {row.server=args[0];row.port=args[1];}
  fs.writeFileSync(file,JSON.stringify(data));
}
`,{mode:0o700});
  fs.writeFileSync(route,'#!/bin/sh\nprintf "interface: en0\\n"\n',{mode:0o700});
  fs.writeFileSync(nc,'#!/bin/sh\nexit 0\n',{mode:0o700});
  fs.writeFileSync(lease,'');
  fs.writeFileSync(core,`#!/bin/sh
if [ "$1" = -t ]; then exit 0; fi
printf '%s\\n' "$2" >"$FORCE6_TEST_READY"
trap 'exit 0' TERM
while :; do sleep 1; done
`,{mode:0o700});
  const command=privilegedCommand(lease,process.pid,config)
    .replace("'/Applications/Clash Verge.app/Contents/MacOS/verge-mihomo'",`'${core}'`)
    .replace(/^\/usr\/bin\/codesign .*$/m,':')
    .replace('networksetup=/usr/sbin/networksetup',`networksetup='${setup}'`)
    .replace('/sbin/route',`'${route}'`)
    .replaceAll('/usr/bin/nc',`'${nc}'`)
    .replace('/private/tmp/ustb-force-ipv6.XXXXXXXX',path.join(temp,'stage.XXXXXXXX'))
    .replace('base64 -D',process.platform==='darwin'?'base64 -D':'base64 -d');
  const launcher=spawn('/bin/sh',['-c',command],{
    stdio:'ignore',env:{...process.env,FORCE6_TEST_READY:ready,FORCE6_TEST_SETTINGS:settings},
  });
  const exited=once(launcher,'exit');
  try{
    for(let i=0;i<40&&!fs.existsSync(ready)&&launcher.exitCode===null;i++)await delay(50);
    assert.ok(fs.existsSync(ready),'test core started');
    for(let i=0;i<40&&Object.values(JSON.parse(fs.readFileSync(settings))).some(x=>x.enabled!=='Yes');i++)await delay(50);
    for(const proxy of Object.values(JSON.parse(fs.readFileSync(settings)))){
      assert.equal(proxy.server,'127.0.0.1');
      assert.equal(proxy.port,'17928');
      assert.equal(proxy.enabled,'Yes');
    }
    assert.equal(launcher.exitCode,null,'the authorization shell must remain attached');
    const stage=fs.readFileSync(ready,'utf8').trim();
    fs.unlinkSync(lease);
    const [status]=await Promise.race([exited,delay(7000,null,{ref:false})])||[];
    assert.equal(status,0);
    assert.equal(fs.existsSync(stage),false,'release removes the temporary stage');
    assert.deepEqual(JSON.parse(fs.readFileSync(settings)),initial,'release restores all prior proxy endpoints and flags');
  }finally{
    fs.rmSync(lease,{force:true});
    if(launcher.exitCode===null){launcher.kill();await exited;}
    fs.rmSync(temp,{recursive:true,force:true});
  }
});


test('external config replaces legacy defaults, validates permissions and never follows a private-key symlink',{skip:process.platform==='win32'},t=>{
  const root=fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(),'ustb-force6-config-')));
  t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
  assert.throws(()=>loadForceConfig(root,'dualStack','darwin'),/未配置/);
  const folder=path.join(root,'force-ipv6');
  fs.mkdirSync(folder,{mode:0o700});
  const file=path.join(folder,'config.json');
  fs.writeFileSync(file,JSON.stringify(example),{mode:0o600});
  const identity=path.join(folder,example.exits.dualStack.identityFile);
  assert.equal(loadForceConfig(root,'dualStack','darwin').keyReady,false);
  fs.symlinkSync(file,identity);
  assert.throws(()=>loadForceConfig(root,'dualStack','darwin'),/权限无效/);
  fs.unlinkSync(identity);
  fs.writeFileSync(identity,'synthetic identity',{mode:0o600});
  fs.chmodSync(file,0o644);
  assert.throws(()=>loadForceConfig(root,'dualStack','darwin'),/权限无效/);
  fs.chmodSync(file,0o600);
  const result=loadForceConfig(root,'dualStack','darwin');
  assert.equal(result.keyReady,true);
  const args=sshArguments(result,'/fixture/known_hosts');
  for(const option of ['StrictHostKeyChecking=yes','GlobalKnownHostsFile=/dev/null','HostKeyAlgorithms=ssh-ed25519','IdentityAgent=none'])assert.ok(args.includes(option));
  assert.deepEqual(args.slice(-5),['22','-l','example_user','--','2001:db8:10::1']);
  const unsafe=structuredClone(example);
  unsafe.direct.domains=['example.org,DIRECT'];
  fs.writeFileSync(file,JSON.stringify(unsafe));
  assert.throws(()=>loadForceConfig(root,'dualStack','darwin'),/配置或文件权限无效/);
  unsafe.direct.domains=[];
  unsafe.exits.dualStack.identityFile='../outside';
  fs.writeFileSync(file,JSON.stringify(unsafe));
  assert.throws(()=>loadForceConfig(root,'dualStack','darwin'),/配置或文件权限无效/);
});

test('Mac starts off, uses the selected SSH transport and cleans up on failed verification or stop',async()=>{
  const {EventEmitter}=require('node:events');
  for(const exit of ['dualStack','connect']){
    let child,active,finish,started=0,fail=true;
    const worker=new ForceIPv6({platform:'darwin',ops:{
      load:()=>({...config,...example.exits[exit],exit}),coreReady:()=>true,preflight:async()=>{},
      portOpen:async port=>port===17928?Boolean(active&&fs.existsSync(active)):Boolean(child&&child.exitCode===null),
      spawn:(_bin,args)=>{
        assert.ok(args.includes(exit==='connect'?'-L':'-D'));
        const keys=args.find(arg=>arg.startsWith('UserKnownHostsFile=')).split('=')[1];
        assert.match(fs.readFileSync(JSON.parse(keys),'utf8'),/ssh-ed25519/);
        child=new EventEmitter();child.exitCode=null;
        child.kill=()=>{child.exitCode=0;};
        return child;
      },
      prepareExitTargets:async()=>[{family:4}],
      exitProbe:async(_target,upstream)=>({family:4,ok:upstream||!fail,address:'198.51.100.20'}),
      launch:lease=>{active=lease;started++;return new Promise(resolve=>{finish=resolve;});},
      delay:async()=>{if(active&&!fs.existsSync(active))finish();},
    }});
    assert.equal(worker.snapshot().phase,'off');
    worker.select(exit);
    const pending=worker.start();
    await assert.rejects(worker.start(),/正在切换/);
    await assert.rejects(pending,/出口验收/);
    assert.equal(child.exitCode,0);
    assert.equal(fs.existsSync(active),false);
    await worker.stop();
    fail=false;
    await worker.start();
    await worker.start();
    assert.equal(started,2);
    assert.equal(worker.snapshot().phase,'on');
    await worker.stop();
    assert.equal(worker.snapshot().phase,'off');
    assert.equal(fs.existsSync(active),false);
  }
});

test('unconfigured Mac reports the reason and never runs system commands',async()=>{
  const worker=new ForceIPv6({platform:'darwin',ops:{
    load:()=>{throw new Error('未配置');},coreReady:()=>true,preflight:()=>assert.fail('ran preflight'),
  }});
  assert.equal(worker.snapshot().available,false);
  assert.match(worker.snapshot().configurationMessage,/未配置/);
  await assert.rejects(worker.start(),/未配置/);
  assert.equal(worker.snapshot().phase,'off');
});
