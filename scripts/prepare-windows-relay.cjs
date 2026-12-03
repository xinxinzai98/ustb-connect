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
const curl=process.platform==='win32'?'curl.exe':'curl';
const upstreamLicense='https://api.github.com/repos/MetaCubeX/mihomo/contents/LICENSE?ref=v1.19.33';
const sha256=bytes=>createHash('sha256').update(bytes).digest('hex');

try{
  const entries={};
  for(const [index,asset] of assets.entries()){
    const archive=process.argv[index+2]||path.join(scratch,`asset-${index}.zip`);
    if(!process.argv[index+2])execFileSync(curl,['-fsSL','--max-time','90',asset.url,'-o',archive],{stdio:'inherit'});
    if(sha256(fs.readFileSync(archive))!==asset.hash)throw new Error(`Checksum mismatch: ${asset.url}`);
    for(const [entry,name] of Object.entries(asset.files)){
      const [program,args]=process.platform==='win32'?['tar.exe',['-xOf',archive,entry]]:['unzip',['-p',archive,entry]];
      entries[name]=execFileSync(program,args,{maxBuffer:80*1024*1024});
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
