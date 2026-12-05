'use strict';
const {execFileSync}=require('node:child_process');
const {createHash}=require('node:crypto');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {HASHES}=require('../src/windows-force-ipv6.cjs');

const assets=[
  {
    url:'https://github.com/MetaCubeX/mihomo/releases/download/v1.19.33/mihomo-windows-amd64-v1-v1.19.33.zip',
    api:'https://api.github.com/repos/MetaCubeX/mihomo/releases/assets/663189091',
    hash:'fb0b960eff568459502d4ebe53e9cca203053d86ec9024fe935f19615d74d9aa',
    files:{'mihomo-windows-amd64-v1.exe':'mihomo.exe'},
  },
  {
    url:'https://www.wintun.net/builds/wintun-0.14.1.zip',
    hash:'07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51',
    files:{'wintun/bin/amd64/wintun.dll':'wintun.dll','wintun/LICENSE.txt':'WINTUN-LICENSE.txt'},
  },
];
const destination=path.join(__dirname,'..','service','windows-relay');
const scratch=fs.mkdtempSync(path.join(os.tmpdir(),'ustb-windows-relay-'));
const windows=process.platform==='win32';
const curl=windows?'curl.exe':'curl';
const extractor=windows?path.join(process.env.SystemRoot||'C:\\Windows','System32','tar.exe'):'unzip';
const upstreamLicense='https://api.github.com/repos/MetaCubeX/mihomo/contents/LICENSE?ref=v1.19.33';
const sha256=bytes=>createHash('sha256').update(bytes).digest('hex');

function verifyArchive(archive,asset){
  const actual=sha256(fs.readFileSync(archive));
  if(actual!==asset.hash)throw new Error(`ZIP SHA-256 mismatch: expected ${asset.hash}, received ${actual}`);
}

function downloadArchive(archive,asset){
  const sources=[{url:asset.url,headers:[]}];
  if(asset.api)sources.push({url:asset.api,headers:['-H','Accept: application/octet-stream']});
  const failures=[];
  for(const {url,headers} of sources){
    fs.rmSync(archive,{force:true});
    let response;
    try{
      response=execFileSync(curl,[
        '-fsSL','--proto','=https','--proto-redir','=https','--max-time','90',
        ...headers,'--write-out','HTTP %{http_code}, %{size_download} bytes, %{content_type}',
        '-o',archive,url,
      ],{encoding:'utf8'});
      verifyArchive(archive,asset);
      return;
    }catch(error){
      const detail=response ? `${response}; ${error.message}`
        : `curl exit ${error.status ?? 'unknown'}; ${String(error.stdout || error.stderr || error.message).trim()}`;
      failures.push(`${url}: ${detail}`);
    }
  }
  throw new Error(`Unable to download verified ZIP:\n${failures.join('\n')}`);
}

try{
  const entries={};
  for(const [index,asset] of assets.entries()){
    const localArchive=process.argv[index+2];
    const archive=localArchive?path.resolve(localArchive):path.join(scratch,`asset-${index}.zip`);
    if(localArchive){
      try{verifyArchive(archive,asset);}
      catch(error){throw new Error(`${archive}: ${error.message}`,{cause:error});}
    }else{
      downloadArchive(archive,asset);
    }
    for(const [entry,name] of Object.entries(asset.files)){
      const args=windows?['-xOf',path.basename(archive),entry]:['-p',archive,entry];
      entries[name]=execFileSync(extractor,args,{cwd:path.dirname(archive),maxBuffer:80*1024*1024});
    }
  }
  for(const [name,hash] of Object.entries(HASHES)){
    if(sha256(entries[name])!==hash)throw new Error(`Checksum mismatch: ${name}`);
  }
  const license=JSON.parse(execFileSync(curl,['-fsSL','--max-time','20',upstreamLicense],{encoding:'utf8'}));
  if(license.encoding!=='base64')throw new Error('Mihomo license download failed');
  entries['MIHOMO-LICENSE.txt']=Buffer.from(license.content,'base64');
  entries['UPSTREAM.txt']='Mihomo v1.19.33 source: https://github.com/MetaCubeX/mihomo/tree/v1.19.33\nWintun 0.14.1 source and binaries: https://www.wintun.net/\n';
  fs.mkdirSync(destination,{recursive:true});
  for(const [name,bytes] of Object.entries(entries))fs.writeFileSync(path.join(destination,name),bytes);
  console.log('Verified Windows x64 relay components are ready.');
}finally{fs.rmSync(scratch,{recursive:true,force:true});}
