'use strict';
const fs=require('node:fs');
const path=require('node:path');
const os=require('node:os');
const {Engine}=require('./engine.cjs');
const {CampusTransport}=require('./transport.cjs');
const {MachineStore,atomic,recentLogs}=require('./store.cjs');
const {measureConnection,diagnosticContext}=require('./connection-diagnostics.cjs');
const {machineRoot,legacyTask}=require('./platform.cjs');
const {serve}=require('./control.cjs');
const {WindowsMv6}=require('./windows-mv6.cjs');

async function main(){
  if(process.platform==='darwin'&&process.getuid()!==0)throw new Error('系统后台需要 root 身份');
  const root=machineRoot();
  if(!fs.existsSync(root)||fs.lstatSync(root).isSymbolicLink())throw new Error('系统后台目录无效');
  const token=fs.readFileSync(path.join(root,'controller.token'),'utf8').trim();
  const store=new MachineStore(root);const data=await store.load();
  const bootEpoch=Date.now()-os.uptime()*1000;
  const sameBoot=typeof data.runtime?.bootEpoch==='number'&&Math.abs(data.runtime.bootEpoch-bootEpoch)<60000;
  const engine=new Engine({transport:new CampusTransport(),data,persist:async value=>store.save({...value,runtime:{...value.runtime,bootEpoch}})});
  const mv6=process.platform==='win32'?new WindowsMv6({root,legacyRunning:()=>engine.state.running||Boolean(engine.busy)}):null;
  const logs=path.join(root,'diagnostics.jsonl');
  engine.logs=recentLogs(logs);
  engine.on('log',record=>{
    if(fs.existsSync(logs)&&fs.statSync(logs).size>5*1024*1024)fs.renameSync(logs,logs+'.1');
    fs.appendFileSync(logs,JSON.stringify(record)+'\n',{mode:0o600});
  });
  engine.on('change',state=>atomic(path.join(root,'status.json'),JSON.stringify({time:Date.now(),version:require('../package.json').version,pid:process.pid,status:state.status,running:state.running,campus:state.campus,ipv4:state.ipv4,ipv6:state.ipv6,lastCheckedAt:state.lastCheckedAt})));
  let diagnosis;
  const diagnose=signal=>{
    if(diagnosis)throw new Error('DiagnosisInProgress');
    diagnosis=measureConnection({transport:engine.transport,policy:{...engine.policy},legacy:legacyTask,signal});
    return diagnosis.finally(()=>{diagnosis=null;});
  };
  const server=await serve(engine,{token,mv6,diagnose});
  if(data.runtime?.running&&(data.settings?.startOnBoot||sameBoot))await engine.start();
  else engine.changed();
  if(mv6?.policy.enabled){mv6.startTimer();void mv6.cycle().catch(()=>{});}
  let previousNetwork=diagnosticContext(),lastTick=Date.now(),pendingRefresh=false;
  const networkWatch=setInterval(()=>{
    const now=Date.now(),network=diagnosticContext();
    if(network!==previousNetwork||now-lastTick>20000)pendingRefresh=true;
    if(!engine.state.running)pendingRefresh=false;
    if(pendingRefresh&&!engine.busy){
      pendingRefresh=false;
      engine.state.failures=0;
      engine.beginCheck();
    }
    previousNetwork=network;lastTick=now;
  },5000);
  networkWatch.unref();
  const heartbeat=setInterval(()=>engine.changed(),30000);heartbeat.unref();
  const exit=async()=>{clearInterval(networkWatch);mv6?.dispose();engine.dispose();await engine.save();server.close(()=>process.exit(0));setTimeout(()=>process.exit(0),2000).unref();};
  process.once('SIGTERM',exit);process.once('SIGINT',exit);
}

main().catch(()=>{process.stderr.write('BKQL 系统后台未启动，请检查服务目录权限与系统凭据存储。\n');process.exitCode=1;});
