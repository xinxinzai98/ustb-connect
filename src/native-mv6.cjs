'use strict';
const {createHash}=require('node:crypto');
const net=require('node:net');
const {PORTAL_HOST,global6}=require('./protocol.cjs');

const hosts=[PORTAL_HOST,'cipp.ustb.edu.cn'];
const hour=3600000;
function canonical6(address){
  return global6(address||'')?new URL(`http://[${address}]/`).hostname:'';
}
function associationUrl(location,source,records){
  const url=new URL(location);
  if(/\s/.test(location)||url.protocol!=='http:'||url.port||url.pathname!=='/1.htm'||url.username||url.password||url.hash)
    throw new Error('InvalidMv6Redirect');
  const pinned=records.get(url.hostname);
  if(net.isIP(pinned)!==4)throw new Error('UntrustedMv6Host');
  const fields=url.searchParams;
  if(fields.getAll('mv6').length!==1||fields.getAll('url').length>1||[...fields.keys()].some(k=>k!=='mv6'&&k!=='url'))
    throw new Error('InvalidMv6Fields');
  const raw=fields.get('mv6');
  const target=raw.includes(':')?raw:/^[a-f0-9]{32}$/i.test(raw)?raw.match(/.{4}/g).join(':'):'';
  if(!canonical6(source)||canonical6(target)!==canonical6(source))throw new Error('Mv6AddressChanged');
  url.searchParams.delete('url');
  return {url:url.href,address:pinned};
}

async function discoverMv6(info,signal,{read,lookup}){
  const [portal,lists]=await Promise.all([
    lookup(PORTAL_HOST,6,signal),
    Promise.all(hosts.map(async host=>[host,await lookup(host,4,signal)])),
  ]);
  if(!portal.length)return null;
  const options={family:6,localAddress:info.source6,address:portal[0],signal};
  let reply=await read(`http://${PORTAL_HOST}/`,options);
  if(reply.status!==302)reply=await read(`http://${PORTAL_HOST}/1.htm`,options);
  if(reply.status!==302||canonical6(reply.localIP)!==canonical6(info.source6)||
      canonical6(reply.remoteIP)!==canonical6(portal[0]))return null;
  const records=new Map();
  for(const [host,addresses] of lists){
    if(addresses.length)records.set(host,addresses[0]);
    for(const address of addresses)records.set(address,address);
  }
  return associationUrl(reply.headers.location,info.source6,records);
}

async function maintainMv6({transport,context,auth,previous,policy,signal,now,reserve,verify,settle}){
  const currentAddress=canonical6(context.source6);
  if(!currentAddress||!auth.uid||auth.state!=='online')return {state:'notChecked'};
  const owner=createHash('sha256').update(JSON.stringify([auth.uid,auth.ipv4])).digest('hex');
  const bound=canonical6(auth.ipv6);
  if(auth.ipv6&&(!bound||bound!==currentAddress&&(bound!==previous?.verified||owner!==previous?.owner)))return {state:'otherBinding'};
  const timestamp=now();
  if(previous?.at&&(timestamp<previous.at||timestamp-previous.at<hour*2**Math.min(previous.failures||0,3)))
    return {state:'backoff'};
  if(previous?.retryAt>timestamp)return {state:'backoff'};
  let link;
  try{link=await transport.discoverMv6(context,signal);}catch{verify();}
  if(!link){
    verify();
    const misses=Math.min((previous?.misses||0)+1,5);
    await reserve({...previous,misses,retryAt:timestamp+60000*2**(misses-1)});
    return {state:'notConfirmed'};
  }
  const fresh=await transport.context(policy,signal);
  if(!fresh.link||!fresh.routeOk||fresh.legacyRunning||fresh.interface!==context.interface||
      fresh.ssid!==context.ssid||fresh.source4!==context.source4||canonical6(fresh.source6)!==currentAddress)
    return {state:'changed'};
  const status=await transport.auth(fresh,signal);
  if(status.state!=='online'||status.uid!==auth.uid||status.ipv4!==auth.ipv4||status.ipv6!==auth.ipv6)
    return {state:'changed'};
  verify();
  const attempt={at:now(),failures:Math.min((previous?.failures||0)+1,3),verified:owner===previous?.owner?previous.verified:'',owner};
  await reserve(attempt);
  verify();
  try{await transport.submitMv6(link,fresh,signal);}catch{return {state:'backoff'};}
  await settle();
  verify();
  const probe=await transport.probe6(fresh,signal);
  if(probe.state==='online')await reserve({...attempt,failures:0,verified:currentAddress});
  return probe.state==='online'?probe:{state:'backoff'};
}

module.exports={associationUrl,discoverMv6,maintainMv6};
