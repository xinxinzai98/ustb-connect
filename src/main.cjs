'use strict';
const {app,BrowserWindow,ipcMain,Menu,Tray,nativeImage,dialog,shell,safeStorage,powerMonitor,clipboard,net,session}=require('electron');
const path=require('node:path');const fs=require('node:fs');
const {Engine,SimulationTransport}=require('./engine.cjs');
const {DraftStore}=require('./store.cjs');const {dispatch,call,METHODS,stopMonitoring}=require('./control.cjs');
const {diagnosticContext,localDiagnosis,proxyFinding}=require('./connection-diagnostics.cjs');
const {CampusTransport}=require('./transport.cjs');
const {checkUpdates}=require('./check-updates.cjs');
const installer=require('./installer.cjs');
const {publicError,STATUSES}=require('./model.cjs');
const {trayInformation}=require('./tray.cjs');
const {draftData,desktopSnapshot,requireDesktopAction}=require('./desktop-state.cjs');
const {MacMv6}=require('./mac-mv6.cjs');
const {WindowsMv6Desktop}=require('./windows-mv6-desktop.cjs');
const {ForceIPv6}=require('./force-ipv6.cjs');
const {WindowsForceIPv6}=require('./windows-force-ipv6.cjs');

const preview=process.argv.includes('--preview')||process.env.BKQL_UI_TEST==='1';
const mv6=!preview&&process.platform==='win32'?new WindowsMv6Desktop():new MacMv6({platform:preview?'preview':process.platform});
if(preview){
  const root=path.join(require('node:os').tmpdir(),`BKQL-Preview-${process.pid}`);
  fs.mkdirSync(root,{recursive:true,mode:0o700});app.setPath('userData',root);
}
const forceIPv6=preview?new ForceIPv6({platform:'preview'}):process.platform==='win32'
  ?new WindowsForceIPv6({root:app.getPath('userData')})
  :new ForceIPv6({root:app.getPath('userData')});
const assets=path.join(__dirname,'..','assets');
let window,tray,engine,store,trayMetrics;let mode=preview?'simulation':'setup',lastSnapshot=null,quitting=false;let systemConnected=false,serviceSeen=false,systemRunning=null,serviceVersion=null,serviceDiagnosticContext=null;
let diagnosis=null,updateRequest=null,updateResult=null;
function refreshUpdate(){
  if(preview)return Promise.resolve({state:'current'});
  updateRequest ||= checkUpdates(app.getVersion()).then(result=>{
    updateResult=result;return result;
  }).finally(()=>{updateRequest=null;});
  return updateRequest;
}

const extraMethods=new Set(['connectionDiagnostics','checkUpdates','openUpdate','loadDemo','setScene','setMode','installationInfo','installBackend','importAccounts','exportDiagnostics','openLogFolder','syncDraft','stopAll','mv6Command','mv6OpenLog','mv6AddressOptions','mv6SetAddressMode','mv6EnrollSession','mv6AssociateOnce','forceIPv6']);
function presentation(snapshot){return {...desktopSnapshot(snapshot,{mode,connected:systemConnected,preview}),platform:process.platform,arch:process.arch,version:app.getVersion(),statusLabels:STATUSES,preview,mv6:mv6.snapshot(),forceIPv6:forceIPv6.snapshot(),
  service:{connected:systemConnected,known:serviceSeen,running:systemRunning,version:serviceVersion,compatible:serviceVersion===app.getVersion(),diagnosticContext:systemConnected?serviceDiagnosticContext:null,mode,installed:serviceSeen,kind:process.platform==='win32'?'SYSTEM 开机任务':'macOS LaunchDaemon'},
  mode,localNetwork:preview?null:diagnosticContext(),update:updateResult?.state==='available'?{version:updateResult.version,summary:updateResult.summary}:null,...(preview?{simulationScene:engine.transport.scene||'healthy',ui:{tray:trayMetrics}}:{})};}
function publish(snapshot){lastSnapshot=presentation(snapshot);window?.webContents.send('bkql:state',lastSnapshot);return lastSnapshot;}
function observedService(value){serviceVersion=value.version||'legacy';systemConnected=value.version===app.getVersion()&&value.mode!=='simulation';serviceSeen=true;serviceDiagnosticContext=value.diagnosticContext||null;systemRunning=systemConnected?value.running:null;mv6.observed?.(value,systemConnected);return value;}
async function status(){if(mode==='system'){try{return publish(observedService(await call('status')));}catch{systemConnected=false;systemRunning=null;mv6.disconnected?.();return publish(lastSnapshot||engine.snapshot());}}return publish(engine.snapshot());}
async function stopAll(){
  const includeService=!preview&&(serviceSeen||Boolean(require('./platform.cjs').connectionInfo()));
  const [result,mv6Result]=await Promise.all([stopMonitoring(engine,{includeService,serviceCall:()=>call('stop',{},undefined,{timeout:10000})}),mv6.pauseIfInstalled()]);
  result.ok=result.ok&&mv6Result.ok;
  if(result.systemState==='stopped')observedService(result.systemSnapshot);
  if(result.systemState==='unconfirmed'){systemConnected=false;systemRunning=null;mv6.disconnected?.();}
  const message=!result.ok?'未能确认全部监测已停止。请检查后台服务或使用桌面停止入口。':mv6Result.requested?'本机 IPv6 维护与已连接的自动重连监测均已停止。':preview?'内部测试监测已停止。':includeService?'自动重连监测已停止。':'当前未连接后台服务，本机没有正在执行的网络操作。';
  return {ok:result.ok,message,snapshot:publish(mode==='system'&&result.systemSnapshot?result.systemSnapshot:mode==='system'?lastSnapshot:engine.snapshot())};
}

async function encrypt(text){
  const available=typeof safeStorage.isAsyncEncryptionAvailable==='function'?await safeStorage.isAsyncEncryptionAvailable():safeStorage.isEncryptionAvailable();
  if(!available||(process.platform==='linux'&&safeStorage.getSelectedStorageBackend?.()==='basic_text'))throw new Error('系统安全存储暂不可用，密码未明文落盘');
  return typeof safeStorage.encryptStringAsync==='function'?safeStorage.encryptStringAsync(text):safeStorage.encryptString(text);
}
async function decrypt(bytes){
  if(typeof safeStorage.decryptStringAsync==='function'){const v=await safeStorage.decryptStringAsync(bytes);return typeof v==='string'?v:v.result;}
  return safeStorage.decryptString(bytes);
}
async function demo(){
  if(!preview)throw new Error('此功能仅供内部隔离测试。');
  if(mode!=='simulation')throw new Error('仅可在模拟模式加载示例数据。');
  if(engine.accounts.length)throw new Error('当前已有账号配置。为避免覆盖，未加载示例账号。');
  await engine.upsert({label:'主用校园账号',username:'demo_student_a',password:'DEMO-ONLY-A-NOT-REAL'});
  await engine.upsert({label:'备用校园账号',username:'demo_student_b',password:'DEMO-ONLY-B-NOT-REAL'});
  await engine.saveWifi({ssid:'示例无线网络',security:'wpa2',password:'DEMO-ONLY-WIFI'});
  engine.transport.owner='demo_student_a';await engine.check({readOnly:true,refreshStats:true});return status();
}
function makeWindow(){
  window=new BrowserWindow({width:1240,height:850,minWidth:1020,minHeight:720,show:false,backgroundColor:'#f6f8fc',
    title:'北科校园联网',icon:path.join(assets,'app.png'),
    webPreferences:{preload:path.join(__dirname,'preload.cjs'),contextIsolation:true,nodeIntegration:false,sandbox:true,webSecurity:true}});
  window.loadFile(path.join(__dirname,'..','renderer','index.html'));
  window.once('ready-to-show',()=>window.show());
  window.webContents.setWindowOpenHandler(()=>({action:'deny'}));
  window.webContents.on('will-navigate',(event,url)=>{if(url!==window.webContents.getURL())event.preventDefault();});
  window.on('close',event=>{if(!quitting){event.preventDefault();window.hide();}});
}
function show(){if(!window||window.isDestroyed())makeWindow();else{window.show();window.focus();}}
function makeTray(){
  const icon=nativeImage.createFromPath(path.join(assets,process.platform==='darwin'?'trayTemplate.png':'tray.png'));
  if(process.platform==='darwin')icon.setTemplateImage(true);
  trayMetrics={size:icon.getSize(),scales:icon.getScaleFactors(),template:icon.isTemplateImage()};
  tray=new Tray(icon);tray.setToolTip('北科校园联网');
  const actions=[
    {label:'打开主窗口',click:show},
    {label:'停止全部监测',click:async()=>{try{const result=await stopAll();await dialog.showMessageBox({type:result.ok?'info':'warning',title:'停止监测',message:result.message});}catch{dialog.showErrorBox('停止状态未确认','无法确认监测已停止。请使用桌面停止入口或检查后台服务。');}}},
    {type:'separator'},
    {label:'退出界面（后台服务继续运行）',click:()=>{quitting=true;app.quit();}},
  ];
  if(process.platform==='darwin'){
    let menu;
    const popup=()=>{const snapshot=lastSnapshot||presentation(engine.snapshot());menu=Menu.buildFromTemplate([...trayInformation(snapshot).map(label=>({label,enabled:false})),{type:'separator'},...actions]);tray.popUpContextMenu(menu);};
    tray.on('click',popup);tray.on('right-click',popup);
  }else tray.setContextMenu(Menu.buildFromTemplate(actions));
  tray.on('double-click',show);
}

async function handle(method,body){
  if(!METHODS.has(method)&&!extraMethods.has(method))throw new Error('操作不支持');
  if(method==='status')return status();
  if(method==='checkUpdates'){
    const result=await refreshUpdate();
    if(result.state==='available')publish(lastSnapshot||engine.snapshot());
    return {state:result.state};
  }
  if(method==='openUpdate'){
    if(updateResult?.state==='available')await shell.openExternal(updateResult.url);
    return;
  }
  if(method==='connectionDiagnostics'){
    if(Object.keys(body).length)throw new Error('连接诊断不接受参数');
    if(diagnosis)throw new Error('已有连接诊断正在执行');
    diagnosis=localDiagnosis({preview,transport:preview?null:new CampusTransport(),policy:lastSnapshot?.settings||engine.policy,
      proxy:()=>proxyFinding({resolveProxy:url=>session.defaultSession.resolveProxy(url),fetch:net.fetch})}).finally(()=>{diagnosis=null;});
    return diagnosis;
  }
  if(method==='stopAll')return stopAll();
  if(method==='forceIPv6'){
    if(!forceIPv6.supported)throw new Error('当前环境不支持强制 IPv6。');
    try{
      if(body.action==='start'&&body.confirm===true)await forceIPv6.start();
      else if(body.action==='copy-key'&&body.confirm===true&&forceIPv6.prepareKey)clipboard.writeText(await forceIPv6.prepareKey());
      else if(body.action==='refresh'&&(forceIPv6.phase==='off'||forceIPv6.phase==='error'))forceIPv6.refresh();
      else if(body.action==='select')forceIPv6.select(body.exit);
      else if(body.action==='stop')await forceIPv6.stop();
      else if(body.action==='verify'&&forceIPv6.phase==='on')await forceIPv6.verify();
      else throw new Error('请确认开启，或先启用强制 IPv6。');
    }catch(error){return {ok:false,error:publicError(error),desktop:await status()};}
    return {ok:true,desktop:await status()};
  }
  if(method==='mv6Command'){const result=await mv6.command(body.action);return {...result,desktop:await status()};}
  if(method==='mv6EnrollSession'||method==='mv6AssociateOnce'){
    if(preview||process.platform!=='win32'||!systemConnected)throw new Error('请先连接 Windows 系统后台');
    const result=method==='mv6EnrollSession'?await mv6.enroll(body):await mv6.associateOnce(body);
    return {...result,desktop:await status()};
  }
  if(method==='mv6AddressOptions')return mv6.addressOptions(body);
  if(method==='mv6SetAddressMode'){
    if(body.confirm!==true)throw new Error('需要确认固定地址的系统修改范围');
    return mv6.prepareAddressChange(body.mode,body.address,{openPath:shell.openPath,folder:path.join(app.getPath('userData'),'installer')});
  }
  if(method==='mv6OpenLog'){
    if(!mv6.snapshot().installed)throw new Error('本机 IPv6 维护尚未配置');
    let file;
    if(process.platform==='win32'){
      const data=await mv6.diagnostics();file=path.join(app.getPath('userData'),'mv6-diagnostics.json');fs.writeFileSync(file,JSON.stringify(data,null,2),{mode:0o600});
    }else file=mv6.logFile();
    const error=await shell.openPath(file);if(error)throw new Error('本机 IPv6 日志暂不可打开');return {opened:true};
  }
  if(method==='loadDemo')return demo();
  if(method==='setScene'){if(!preview||mode!=='simulation')throw new Error('此功能仅供内部隔离测试。');engine.transport.setScene(body.scene);engine.state.failures=0;await engine.check({readOnly:true,refreshStats:true});return status();}
  if(method==='setMode'){
    if(body.mode!=='system')throw new Error('运行模式无效');
    if(preview)throw new Error('隔离测试模式不允许连接或安装后台服务。');
    try{const value=observedService(await call('status'));if(!systemConnected)return {installationRequired:true,versionMismatch:true};mode='system';return publish(value);}
    catch{return {installationRequired:true,info:installer.summary()};}
  }
  if(method==='installationInfo')return installer.summary();
  if(method==='installBackend'){
    if(body.confirm!==true)throw new Error('需要确认安装范围');
    return installer.install({app,isPreview:preview,openPath:shell.openPath});
  }
  if(method==='syncDraft'){
    if(mode!=='system'||!systemConnected)throw new Error('请先连接系统后台');
    if(engine.accounts.some(a=>a.username.startsWith('demo_')||a.password.startsWith('DEMO-ONLY-'))||engine.wifi.password?.startsWith('DEMO-ONLY-'))throw new Error('请先替换演示账号和无线配置，演示凭据不会导入真实后台');
    const existing=await call('status');
    if(existing.accounts.length)throw new Error('系统后台已有账号，请直接在账号页面管理，避免覆盖');
    for(const item of engine.accounts)await call('upsertAccount',{label:item.label,username:item.username,password:item.password,enabled:item.enabled});
    if(engine.wifi.ssid)await call('saveWifi',engine.wifi);
    await call('settings',engine.policy);return status();
  }
  if(method==='importAccounts'){
    const result=await dialog.showOpenDialog(window,{title:'导入校园网账号',properties:['openFile'],filters:[{name:'账号 JSON',extensions:['json']}]});
    if(result.canceled)return {cancelled:true};
    const file=result.filePaths[0];if(file.startsWith('\\\\')||fs.statSync(file).size>131072)throw new Error('请选择本地的小型账号 JSON');
    let value;try{value=JSON.parse(fs.readFileSync(file,'utf8').replace(/^\uFEFF/,''));}catch{throw new Error('账号文件格式不正确');}
    const list=Array.isArray(value.accounts)?value.accounts:[value];
    if(list.length<1||list.length>12)throw new Error('账号文件数量应为 1–12 个');
    // Validate the entire batch before changing any account.
    const validate=require('./model.cjs').account;const checked=list.map(item=>validate(item));
    if(new Set(checked.map(a=>a.username.toLowerCase())).size!==checked.length)throw new Error('导入文件包含重复账号');
    const active=mode==='system'?await call('status'):engine.snapshot();
    if(active.accounts.length+checked.filter(a=>!active.accounts.some(x=>x.username.toLowerCase()===a.username.toLowerCase())).length>12)throw new Error('合并后超过 12 个账号');
    for(const item of checked){const previous=active.accounts.find(a=>a.username.toLowerCase()===item.username.toLowerCase());const payload={...item,id:previous?.id};if(mode==='system')await call('upsertAccount',payload);else await engine.upsert(payload);}
    return status();
  }
  if(method==='exportDiagnostics'){
    const data=mode==='system'?await call('diagnostics'):engine.diagnostics();
    const result=await dialog.showSaveDialog(window,{title:'导出脱敏诊断',defaultPath:`USTB-Diagnostics-${new Date().toISOString().slice(0,10)}.json`,filters:[{name:'诊断 JSON',extensions:['json']}]});
    if(result.canceled)return {cancelled:true};fs.writeFileSync(result.filePath,JSON.stringify(data,null,2),{mode:0o600});return {saved:true};
  }
  if(method==='openLogFolder'){await shell.openPath(mode==='system'?require('./platform.cjs').machineRoot():app.getPath('userData'));return {opened:true};}
  requireDesktopAction(method,{mode,connected:systemConnected,preview});
  const value=mode==='system'?await call(method,body):await dispatch(engine,method,body);
  return publish(value);
}

if(!app.requestSingleInstanceLock()){app.quit();}
else{
  app.on('second-instance',show);
  app.whenReady().then(async()=>{
    store=new DraftStore(app.getPath('userData'),{encrypt,decrypt,memory:preview});
    // Do not overwrite an existing vault if the OS cannot decrypt it.
    const saved=await store.load();const data=preview?saved:draftData(saved);
    const transport=preview?new SimulationTransport():{simulated:false};let epoch=Date.now();let base=Date.now();
    const now=preview?()=>epoch+(Date.now()-base)*transport.timeScale:Date.now;
    engine=new Engine({transport,data,persist:value=>store.save(value),now});
    engine.on('change',value=>{if(mode!=='system')publish(value);});
    ipcMain.handle('bkql:call',async(event,payload)=>{
      if(!window||event.sender!==window.webContents||event.senderFrame!==window.webContents.mainFrame)throw new Error('请求来源不正确');
      if(!payload||typeof payload.method!=='string'||JSON.stringify(payload).length>65536)throw new Error('请求格式不正确');
      try{return await handle(payload.method,payload.body||{});}catch(error){throw new Error(publicError(error));}
    });
    Menu.setApplicationMenu(Menu.buildFromTemplate([
      ...(process.platform==='darwin'?[{label:'北科校园联网',submenu:[{role:'about'},{type:'separator'},{label:'退出界面',click:()=>{quitting=true;app.quit();}}]}]:[]),
      {label:'编辑',submenu:[{role:'undo'},{role:'redo'},{type:'separator'},{role:'cut'},{role:'copy'},{role:'paste'},{role:'selectAll'}]},
      {label:'窗口',submenu:[{role:'minimize'},{label:'显示主窗口',click:show}]}
    ]));
    makeWindow();makeTray();
    void refreshUpdate().then(result=>{if(result.state==='available')publish(lastSnapshot||engine.snapshot());});
    if(preview)await demo();
    else if(require('./platform.cjs').connectionInfo()){
      try{const value=observedService(await call('status'));if(systemConnected){mode='system';publish(value);}else publish(engine.snapshot());}catch{publish(engine.snapshot());}
    }
    setInterval(async()=>{if(mode==='system'||serviceSeen){try{const value=observedService(await call('status'));publish(mode==='system'?value:engine.snapshot());}catch{systemConnected=false;systemRunning=null;mv6.disconnected?.();if(lastSnapshot)publish(mode==='system'?lastSnapshot:engine.snapshot());}}else if(!preview&&(mv6.snapshot().installed||forceIPv6.supported))publish(engine.snapshot());},3000).unref();
    powerMonitor.on('resume',()=>{if(mode==='simulation'&&engine.state.running)setTimeout(()=>engine.check(),3000);});
    app.on('activate',show);
  }).catch(()=>{dialog.showErrorBox('北科校园联网启动失败','无法加载本机配置或安全存储。请检查系统权限后重试；尚未提交校园网认证。');app.quit();});
  app.on('before-quit',()=>{quitting=true;forceIPv6.phase='stopping';forceIPv6.release();engine?.dispose();});
  app.on('window-all-closed',()=>{});
}
