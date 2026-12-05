'use strict';
const http=require('node:http');
const https=require('node:https');
const dns=require('node:dns').promises;
const zlib=require('node:zlib');
const net=require('node:net');
const platform=require('./platform.cjs');
const P=require('./protocol.cjs');
const {discoverMv6}=require('./native-mv6.cjs');
const campusOrigin=`http://${P.PORTAL_HOST}`;

function decode(bytes,headers={}) {
  const encoding=String(headers['content-encoding']||'').toLowerCase();
  const options={maxOutputLength:262144};
  if(encoding==='gzip')bytes=zlib.gunzipSync(bytes,options);
  else if(encoding==='deflate')bytes=zlib.inflateSync(bytes,options);
  else if(encoding==='br')bytes=zlib.brotliDecompressSync(bytes,options);
  if(bytes.length>262144)throw new Error('ResponseTooLarge');
  const charset=String(headers['content-type']||'').match(/charset\s*=\s*["']?([\w-]+)/i)?.[1];
  if(charset){try{return new TextDecoder(charset).decode(bytes);}catch{}}
  try{return new TextDecoder('utf-8',{fatal:true}).decode(bytes);}catch{return new TextDecoder('gb18030').decode(bytes);}
}

function request(url,{method='GET',body='',family=4,localAddress='',address='',signal,timeout=6000}={}) {
  const uri=new URL(url);
  if(uri.username||uri.password||!['http:','https:'].includes(uri.protocol))return Promise.reject(new Error('InvalidDestination'));
  if(localAddress&&net.isIP(localAddress)!==family)return Promise.reject(new Error('WrongAddressFamily'));
  return new Promise((resolve,reject)=>{
    let size=0;const chunks=[];
    const options={method,family,localAddress:localAddress||undefined,signal,rejectUnauthorized:true,agent:false,
      headers:{'Cache-Control':'no-cache, no-store','Accept-Encoding':'gzip, deflate, br'}};
    if(address)options.lookup=(_host,opts,callback)=>opts.all?callback(null,[{address,family}]):callback(null,address,family);
    if(body){options.headers['Content-Type']='application/x-www-form-urlencoded';options.headers['Content-Length']=Buffer.byteLength(body);}
    const req=(uri.protocol==='https:'?https:http).request(uri,options,res=>{
      const connection={localIP:res.socket?.localAddress||'',remoteIP:res.socket?.remoteAddress||'',certificateValid:uri.protocol==='https:'&&res.socket?.authorized===true};
      res.on('data',chunk=>{size+=chunk.length;if(size>262144)req.destroy(new Error('ResponseTooLarge'));else chunks.push(chunk);});
      res.on('error',()=>reject(new Error('NetworkReadFailed')));
      res.on('end',()=>{
        try{
          resolve({status:res.statusCode,headers:res.headers,text:method==='HEAD'?'':decode(Buffer.concat(chunks),res.headers),
            ...connection});
        }catch(error){reject(error);}
      });
    });
    req.setTimeout(timeout,()=>req.destroy(new Error('RequestTimeout')));
    const deadline=setTimeout(()=>req.destroy(new Error('RequestTimeout')),timeout);deadline.unref?.();
    req.once('close',()=>clearTimeout(deadline));
    req.on('error',error=>{const e=new Error('NetworkRequestFailed');e.code=error.code||error.message;reject(e);});
    req.end(body||undefined);
  });
}

async function resolve6(host) {
  try{return (await Promise.race([dns.resolve6(host),new Promise((_,reject)=>{const t=setTimeout(()=>reject(new Error('DnsTimeout')),2500);t.unref?.();})])).find(P.global6)||'';}catch{}
  try{const resolver=new dns.Resolver({timeout:2500,tries:1});resolver.setServers(['223.5.5.5']);return (await resolver.resolve6(host)).find(P.global6)||'';}catch{return '';}
}

class CampusTransport {
  constructor(){this.simulated=false;this.timeScale=1;}
  context(policy,signal){return platform.context(policy,signal);}
  connectWifi(info,policy,signal,configuration){return platform.connectWifi(info,policy,signal,configuration);}
  async auth(info,signal) {
    try{const r=await request(`${campusOrigin}/drcom/chkstatus?callback=dr1002&jsVersion=4.1&v=${Date.now()}`,{localAddress:info.source4,signal});return r.status===200?P.authState(r.text):P.authState('');}
    catch(error){if(signal?.aborted)throw error;return P.authState('');}
  }
  async probe(info,family,signal,diagnostic=false) {
    const source=family===6?info.source6:info.source4;
    if(!source&&!diagnostic)return {state:'noAddress'};
    let tlsFailure=false,dnsFailure=false,timeoutFailure=false,interceptions=0;const peers=[];
    for(const host of ['www.baidu.com','www.qq.com']){
      const address=family===6?await resolve6(host):'';
      if(family===6&&!address){dnsFailure=true;continue;}
      try{
        const r=await request(`https://${host}/`,{method:'HEAD',family,localAddress:source,address,signal});
        const sourceMatches=diagnostic&&!source||r.localIP.replace(/^::ffff:/,'')===source;
        if(r.certificateValid&&sourceMatches&&r.status>=100&&r.status<=599)return {state:'online',httpStatus:r.status,certificateValid:true,localIP:r.localIP,remoteIP:r.remoteIP};
      }catch(error){
        if(signal?.aborted)throw error;
        if(/CERT|TLS|SSL|SELF_SIGNED|UNABLE_TO_VERIFY/.test(error.code||''))tlsFailure=true;
        if(/ENOTFOUND|EAI_AGAIN|ENODATA/.test(error.code||''))dnsFailure=true;
        if(/RequestTimeout|ETIMEDOUT/.test(error.code||''))timeoutFailure=true;
      }
      if(diagnostic)continue;
      try{
        const r=await request(`http://${host}/`,{method:'HEAD',family,localAddress:source,address,signal,timeout:4000});
        if(r.status>=300&&r.status<400&&P.campusRedirect(r.headers.location))interceptions++;
      }catch(error){if(signal?.aborted)throw error;}
      peers.push(host);
    }
    return {state:interceptions>0?'intercepted':tlsFailure?'tlsError':dnsFailure?'dns':diagnostic&&timeoutFailure?'timeout':'unavailable',confirmed:interceptions===2,certificateValid:false};
  }
  probePublic(info,signal){return this.probe(info,4,signal,true);}
  probeResource(info,signal){return probeResource(info,signal);}
  probe4(info,signal){return this.probe(info,4,signal);}
  async probe6(info,signal,allowDefault=false){
    if(!info.source6&&!allowDefault)return {state:'noAddress'};
    try{
      const r=await request('https://api6.ipify.org/',{family:6,localAddress:info.source6,signal});
      const normalize=value=>net.isIP(value)===6?new URL(`http://[${value}]/`).hostname:'';
      const source=normalize(info.source6||(allowDefault?r.localIP:''));
      return {state:r.status===200&&r.certificateValid&&source&&source===normalize(r.localIP)&&source===normalize(r.text.trim())?'online':'unavailable'};
    }catch(error){
      if(signal?.aborted)throw error;
      return {state:/CERT|TLS|SSL/.test(error.code||'')?'tlsError':'unavailable'};
    }
  }
  discoverMv6(info,signal){return discoverMv6(info,signal,{read:request,lookup:async(host,family)=>{
    const resolver=new dns.Resolver({timeout:2500,tries:1});
    const cancel=()=>resolver.cancel();
    signal?.throwIfAborted();
    signal?.addEventListener('abort',cancel,{once:true});
    try{return family===6?(await resolver.resolve6(host)).filter(P.global6):await resolver.resolve4(host);}
    catch{return [];}finally{signal?.removeEventListener('abort',cancel);}
  }});}
  async submitMv6(link,info,signal){
    const response=await request(link.url,{family:4,localAddress:info.source4,address:link.address,signal});
    if(response.localIP!==info.source4||response.remoteIP!==link.address||response.status>=400)throw new Error('Mv6NotConfirmed');
  }
  async login(info,item,signal) {
    const r=await request(`${campusOrigin}/drcom/login`,{method:'POST',body:P.loginForm(item),localAddress:info.source4,signal,timeout:8000});
    const result=P.loginReply(r.text);
    if(result.errorCode&&!result.errorCode.includes(item.username)&&!result.errorCode.includes(item.password)){
      try{
        const extra=await request(`${campusOrigin}:801/eportal/portal/err_code/loadErrorPrompt?callback=dr1005&error_code=${encodeURIComponent(result.errorCode)}&jsVersion=4.1&v=${Date.now()}`,{localAddress:info.source4,signal});
        const value=P.jsonp(extra.text);
        if(['1','ok'].includes(String(value?.result)))result.kind=P.failureClass(String(value.error_prompt_zh||value.error_prompt_en||'').slice(0,512));
      }catch(error){if(signal?.aborted)throw error;}
    }
    // Only the fixed classification leaves this method. No portal body/error text is logged.
    return {kind:result.kind,httpStatus:r.status};
  }
  async stats(info,username,signal) {
    const fresh=await this.auth(info,signal);
    if(fresh.state!=='online'||fresh.uid.toLowerCase()!==username.toLowerCase())return P.statistics('','',username);
    const page=await request(`${campusOrigin}/`,{localAddress:info.source4,signal});
    let flow={text:''};
    try{flow=await request(`${campusOrigin}:801/eportal/portal/visitor/loadUserFlow?callback=dr1006&account=${encodeURIComponent(username)}&jsVersion=4.1&v=${Date.now()}`,{localAddress:info.source4,signal});}
    catch(error){if(signal?.aborted)throw error;}
    return P.statistics(page.text,flow.text,username);
  }
}

async function probeResource(info,signal,read=request){
  if(!info.source4)return {state:'noAddress'};
  try{
    const response=await read('https://pubs.acs.org/series/symposium',{
      method:'HEAD',family:4,localAddress:info.source4,signal,
    });
    if(!response.certificateValid)return {state:'tlsError'};
    if(response.localIP?.replace(/^::ffff:/,'')!==info.source4)return {state:'notChecked'};
    const httpStatus=response.status;
    const state=httpStatus>=200&&httpStatus<300?'online':httpStatus>=300&&httpStatus<400?'redirect':
      [401,403,407,451].includes(httpStatus)?'httpDenied':'httpError';
    return {state,httpStatus};
  }catch(error){
    const code=error.code||'';
    return {state:/ENOTFOUND|EAI_AGAIN|ENODATA/.test(code)?'dns':
      /CERT|TLS|SSL|SELF_SIGNED|UNABLE_TO_VERIFY/.test(code)?'tlsError':
      /RequestTimeout|ETIMEDOUT/.test(code)?'timeout':'unavailable'};
  }
}

module.exports={CampusTransport,request,decode,probeResource};
