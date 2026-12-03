'use strict';
const test=require('node:test');
const assert=require('node:assert/strict');
const {configuration}=require('../src/force-ipv6.cjs');
const {WindowsForceIPv6,windowsConfiguration}=require('../src/windows-force-ipv6.cjs');

const fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const example=require('../examples/force-ipv6.example.json');
const config={...example.exits.dualStack,exit:'dualStack',direct:example.direct,keyReady:true};

test('Windows TUN uses the same campus DNS and routing rules as the dual-stack Mac profile',()=>{
  const mac=configuration(config,true);
  const windows=windowsConfiguration(config,'test-key');
  assert.deepEqual(windows.rules,mac.rules);
  assert.deepEqual(windows.dns,mac.dns);
  assert.deepEqual(windows.tun['route-exclude-address'],mac.tun['route-exclude-address']);
  assert.equal(windows.rules.at(-1),'MATCH,dual-stack-ssh');
  assert.equal(windows.tun['auto-route'],true);
  assert.equal(windows.tun['dns-mode'],'native');
  assert.equal(windows.tun['strict-route'],false);
  assert.equal(windows.tun.device,'USTBConnectV4');
  assert.equal(windows['allow-lan'],false);
  assert.equal(windows.proxies[0].type,'ssh');
  assert.equal(windows.proxies[0].server,config.host);
  assert.deepEqual(windows.proxies[0]['host-key'],[config.hostKey]);
  assert.deepEqual(windows.proxies[0]['host-key-algorithms'],['ssh-ed25519']);
});

test('Windows blocks concurrent starts, confirms both routes, and releases the profile on stop and failure',async t=>{
  const folder=fs.mkdtempSync(path.join(os.tmpdir(),'ustb-force6-win-test-'));
  t.after(()=>fs.rmSync(folder,{recursive:true,force:true}));
  const identity=path.join(folder,'fixture-key');
  fs.writeFileSync(identity,'synthetic-key');
  let installed=false,profile,finish,fail=false,launches=0;
  const worker=new WindowsForceIPv6({root:folder,ops:{
    load:()=>{if(!installed)throw new Error('未配置');return {...config,folder,identity};},
    check:()=>{},coreReady:()=>true,keygenReady:()=>false,
    preflight:async()=>{},reachable:async()=>true,tunnelReady:async c=>c.routeProbe6===config.routeProbe6,
    launchSupervisor:file=>{
      profile=file;launches++;
      assert.deepEqual(JSON.parse(fs.readFileSync(file)).proxies[0]['host-key'],[config.hostKey]);
      return new Promise(resolve=>{finish=resolve;});
    },
    probe:async({family})=>({family,ok:!fail}),
    delay:async()=>{if(profile&&!fs.existsSync(profile))finish();},
  }});
  assert.equal(worker.snapshot().available,false);
  await assert.rejects(worker.start(),/未配置/);
  installed=true;
  const start=worker.start();
  await assert.rejects(worker.start(),/正在切换/);
  await start;
  await worker.start();
  assert.equal(launches,1);
  await worker.stop();
  assert.equal(worker.snapshot().phase,'off');
  assert.equal(fs.existsSync(profile),false);
  fail=true;
  await assert.rejects(worker.start(),/出口验收/);
  await worker.stop();
  assert.equal(fs.existsSync(profile),false);
});

test('stopping during Windows preflight cancels startup before creating a profile',async()=>{
  let resume;
  const worker=new WindowsForceIPv6({ops:{
    load:()=>config,coreReady:()=>true,preflight:()=>new Promise(resolve=>{resume=resolve;}),
    launchSupervisor:()=>assert.fail('started supervisor after cancel'),
  }});
  const start=worker.start();
  const stop=worker.stop();
  resume();
  await assert.rejects(start,/已取消启动/);
  await stop;
  assert.equal(worker.snapshot().phase,'off');
});
