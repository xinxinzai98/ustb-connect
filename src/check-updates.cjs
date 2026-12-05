'use strict';
const https=require('node:https');
const releaseRoot='https://github.com/xinxinzai98/ustb-connect/releases/tag/';
const endpoint='https://api.github.com/repos/xinxinzai98/ustb-connect/releases/latest';

function versionParts(value){
  const m=/^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/.exec(value);
  return m&&{core:m.slice(1,4).map(BigInt),pre:m[4]?.split('.')};
}
function newer(remote,local){
  const a=versionParts(remote),b=versionParts(local);
  if(!a||!b)return false;
  for(let i=0;i<3;i++)if(a.core[i]!==b.core[i])return a.core[i]>b.core[i];
  if(!a.pre||!b.pre)return !a.pre&&Boolean(b.pre);
  for(let i=0;i<Math.min(a.pre.length,b.pre.length);i++){
    const x=a.pre[i],y=b.pre[i];
    if(x===y)continue;
    const xn=/^\d+$/.test(x),yn=/^\d+$/.test(y);
    if(xn&&yn)return BigInt(x)>BigInt(y);
    return xn!==yn?!xn:x>y;
  }
  return a.pre.length>b.pre.length;
}
function fetchLatest(){
  return new Promise((resolve,reject)=>{
    const req=https.get(endpoint,{agent:false,signal:AbortSignal.timeout(5000),
      headers:{'User-Agent':'USTB-Connect','Accept':'application/vnd.github+json'}},res=>{
      if(res.statusCode===404){res.resume();resolve(null);return;}
      if(res.statusCode!==200){res.resume();reject(new Error('ReleaseUnavailable'));return;}
      const chunks=[];
      let bytes=0;
      res.on('data',chunk=>{
        bytes+=chunk.length;
        if(bytes>262144)req.destroy(new Error('ReleaseTooLarge'));
        else chunks.push(chunk);
      });
      res.on('end',()=>{try{resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));}catch(error){reject(error);}});
      res.on('error',reject);
    });
    req.on('error',reject);
  });
}
async function checkUpdates(local,fetch=fetchLatest){
  try{
    const release=await fetch();
    if(!release)return {state:'current'};
    const tag=release.tag_name;
    if(typeof tag!=='string'||!versionParts(tag))return {state:'unavailable'};
    if(!newer(tag,local))return {state:'current'};
    const summary=String(release.name||'').replace(/\s+/g,' ').trim().slice(0,120);
    return {state:'available',version:tag.replace(/^v/,''),summary,url:releaseRoot+encodeURIComponent(tag)};
  }catch{return {state:'unavailable'};}
}
module.exports={checkUpdates,newer};
