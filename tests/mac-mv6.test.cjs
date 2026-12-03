'use strict';
const nodeTest=require('node:test');const assert=require('node:assert/strict');
const fs=require('node:fs');const os=require('node:os');const path=require('node:path');
const {MacMv6}=require('../src/mac-mv6.cjs');const {trayInformation}=require('../src/tray.cjs');
const now=1800000000000;
const test=(name,run)=>nodeTest(name,{skip:typeof process.getuid!=='function'?'Requires POSIX ownership and file permissions':false},run);
function fixture(t,{enabled=true,updated=now/1000}={}){
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'ustb-mv6-test-'));t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
  const write=(name,value)=>fs.writeFileSync(path.join(root,name),JSON.stringify(value),{mode:0o600});
  write('policy.json',{owner_uid:process.getuid(),enabled,interface:'en0',uid_hash:'PRIVATE-FINGERPRINT',password:'NEVER-EXPOSE'});
  write('state.json',{status:'OnlineSharedBinding',updated_at:updated,ipv6_public:true,ipv4_public:true,target_ipv6:'2001:db8::1',bound_ipv6:'2001:db8::2',associations:1,restores:0,last_attempt:now/1000-100,private_field:'PRIVATE-RAW-STATUS'});
  fs.writeFileSync(path.join(root,'keeper.py'),'# fixture',{mode:0o600});
  return {root,write,adapter:new MacMv6({root,platform:'darwin',now:()=>now})};
}
test('Mac status is a curated real snapshot without account fingerprints or raw private fields',t=>{
  const {adapter}=fixture(t),s=adapter.snapshot();
  assert.equal(s.fresh,true);assert.equal(s.ipv6Public,true);assert.equal(s.associations,1);assert.equal(s.status,'OnlineSharedBinding');
  assert.equal(s.targetIpv6,'2001:db8::1');assert.equal(s.cooldownUntil,now+3500000);
  assert.doesNotMatch(JSON.stringify(s),/PRIVATE|NEVER-EXPOSE|password|uid_hash/);
});
test('paused and stale jobs cannot present previous connectivity as current',t=>{
  const {adapter,write}=fixture(t,{enabled:false});let s=adapter.snapshot();
  assert.equal(s.status,'Paused');assert.equal(s.ipv6Public,null);assert.equal(s.targetIpv6,null);assert.equal(s.checkedAt,null);
  write('policy.json',{owner_uid:process.getuid(),enabled:true});
  write('state.json',{status:'Online',updated_at:now/1000-181,ipv6_public:true,target_ipv6:'2001:db8::1'});
  write('last-probe.json',{status:'Online',updated_at:now/1000,ipv6_public:true,target_ipv6:'2001:db8::1'});
  s=adapter.snapshot();assert.equal(s.status,'Stale');assert.equal(s.fresh,false);assert.equal(s.targetIpv6,null);assert.equal(s.ipv6Public,null);
  for(const status of ['NetworkChanged','AccountChanged','ProbeUnknown','Paused']){
    write('state.json',{status,updated_at:now/1000,ipv6_public:true,target_ipv6:'2001:db8::1'});
    s=adapter.snapshot();assert.equal(s.fresh,false);assert.equal(s.ipv6Public,null);assert.equal(s.targetIpv6,null);
    assert.equal(s.status,status==='Paused'?'WaitingForCheck':status);
  }
});
test('ordinary Wi-Fi shows fresh native IPv6 without presenting a campus binding',t=>{
  const {adapter,write}=fixture(t);
  const observation={status:'Online',updated_at:now/1000,wifi_only:true,address_mode:'auto',
    ipv6_public:true,ipv4_public:true,target_ipv6:'2001:db8::3',bound_ipv6:'2001:db8::2'};
  write('state.json',observation);
  let s=adapter.snapshot();
  assert.equal(s.wifiOnly,true);
  assert.equal(s.ipv6Public,true);
  assert.equal(s.ipv4Public,null);
  assert.equal(s.targetIpv6,'2001:db8::3');
  assert.equal(s.boundIpv6,null);
  assert.match(s.statusLabel,/当前 Wi-Fi.*外网正常/);

  write('state.json',{...observation,status:'NetworkChanged',ipv6_public:false,target_ipv6:null,wifi_ipv6_reason:'NoGlobalIPv6'});
  s=adapter.snapshot();
  assert.equal(s.fresh,true);
  assert.equal(s.ipv6Public,false);
  assert.match(s.statusLabel,/尚未分配公网 IPv6/);

  write('state.json',{...observation,updated_at:now/1000-181});
  s=adapter.snapshot();
  assert.equal(s.wifiOnly,false);
  assert.equal(s.ipv6Public,null);
  assert.equal(s.targetIpv6,null);
});
test('GUI commands use only fixed password-free actions and verify pause/resume acknowledgements',async t=>{
  const {root,write}=fixture(t);const calls=[];
  const adapter=new MacMv6({root,platform:'darwin',now:()=>now,run:async(file,args,options)=>{
    calls.push({file,args,options});const action=args.at(-1);
    if(action==='pause'||action==='resume')write('policy.json',{owner_uid:process.getuid(),enabled:action==='resume'});
    return {stdout:JSON.stringify({status:action==='probe'?'Online':action==='pause'?'Paused':'Resumed',ipv6_public:true})};
  }});
  for(const action of ['associate-once','login','../keeper.py',undefined])await assert.rejects(adapter.command(action),/操作不支持/);
  assert.equal(calls.length,0);
  assert.equal((await adapter.command('pause')).snapshot.enabled,false);
  assert.equal((await adapter.command('resume')).snapshot.enabled,true);
  await adapter.command('probe');assert.equal(calls.length,3);
  for(const c of calls){assert.equal(c.file,'/opt/homebrew/bin/python3');assert.deepEqual(c.args.slice(0,-1),['-I',path.join(root,'keeper.py'),'--home',root]);assert.equal(c.options.timeout,30000);}
});
test('unsafe private files and failed stop acknowledgement are not treated as successful control',async t=>{
  const {root,adapter}=fixture(t);fs.chmodSync(path.join(root,'policy.json'),0o644);
  assert.equal(adapter.snapshot().status,'Unavailable');await assert.rejects(adapter.command('pause'),/尚不可用/);
  fs.chmodSync(path.join(root,'policy.json'),0o600);adapter.run=async()=>({stdout:'{"status":"Paused"}'});
  assert.deepEqual(await adapter.pauseIfInstalled(),{ok:false,requested:true});
});
test('tray reports the real Mac maintenance independently from a disconnected password-login service',t=>{
  const {adapter}=fixture(t);const rows=trayInformation({mode:'setup',accounts:[],service:{connected:false},mv6:adapter.snapshot()});
  assert.ok(rows.includes('本机 IPv6 维护：已启用'));assert.ok(rows.includes('IPv6：已连通'));assert.ok(rows.includes('后台服务：未连接'));
  assert.doesNotMatch(rows.join('\n'),/PRIVATE|NEVER-EXPOSE/);
});
test('Windows and absent Mac keeper remain unavailable and cannot launch any command',async t=>{
  const {root}=fixture(t);const win=new MacMv6({root,platform:'win32'});
  assert.equal(win.snapshot().installed,false);await assert.rejects(win.command('resume'),/尚不可用/);
  const absent=new MacMv6({root:path.join(root,'absent'),platform:'darwin'});
  assert.equal(absent.snapshot().installed,false);assert.deepEqual(await absent.pauseIfInstalled(),{ok:true,requested:false});
});
test('fixed mode cannot claim success from the previous automatic-address observation',t=>{
  const {adapter,write}=fixture(t);
  write('policy.json',{owner_uid:process.getuid(),enabled:true,address_mode:'fixed',fixed_ipv6:'2001:db8::9'});
  let s=adapter.snapshot();assert.equal(s.status,'FixedSourcePending');assert.equal(s.fresh,false);assert.equal(s.fixedActive,false);assert.equal(s.ipv6Public,null);
  write('state.json',{status:'Online',updated_at:now/1000,address_mode:'fixed',target_ipv6:'2001:db8::9',default_source_ipv6:'2001:db8::9',ipv6_public:true,ipv4_public:true});
  s=adapter.snapshot();assert.equal(s.fixedActive,true);assert.equal(s.targetIpv6,'2001:db8::9');
});
test('fixed option creates only an interactive settings entry and cannot execute administrator commands itself',async t=>{
  const {root,adapter}=fixture(t);fs.writeFileSync(path.join(root,'source_settings.py'),'# settings fixture',{mode:0o600});
  adapter.addressOptions=async()=>({candidates:['2001:db8::9']});
  let opened=null;const options={folder:path.join(root,'commands'),openPath:async file=>{opened=file;return '';}};
  await assert.rejects(adapter.prepareAddressChange('fixed','2001:db8::8',options),/只能选择/);assert.equal(opened,null);
  const result=await adapter.prepareAddressChange('fixed','2001:db8::9',options);
  assert.equal(result.requested,true);const text=fs.readFileSync(opened,'utf8');
  assert.ok(text.includes('source_settings.py'));assert.ok(text.includes("'--address' '2001:db8::9'"));assert.ok(!text.includes('sudo'));
  assert.equal(adapter.snapshot().addressMode,'auto');
});
