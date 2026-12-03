'use strict';
const fs = require('node:fs');
const net = require('node:net');
const path = require('node:path');
const {execFileSync} = require('node:child_process');

const missing = '强制 IPv6 未配置。请在用户数据目录中配置 force-ipv6/config.json。';
const invalid = '强制 IPv6 配置或文件权限无效，请检查外部配置。';
const exits = {dualStack: '双栈 SSH 出口', connect: 'IPv4 CONNECT 出口'};

function checkWindowsAccess(file) {
  const command = `
    $ErrorActionPreference='Stop'
    $p=$env:USTB_FORCE6_CHECK_PATH
    $acl=Get-Acl -LiteralPath $p
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $trusted=@($sid,'S-1-5-18','S-1-5-32-544')
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) { exit 1 }
    foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
      if ($ace.AccessControlType -eq 'Allow' -and $ace.IdentityReference.Value -notin $trusted) { exit 1 }
    }
  `;
  const shell = path.join(process.env.SystemRoot || 'C:\\Windows','System32','WindowsPowerShell','v1.0','powershell.exe');
  execFileSync(shell,['-NoProfile','-NonInteractive','-EncodedCommand',Buffer.from(command,'utf16le').toString('base64')],{
    env:{...process.env,USTB_FORCE6_CHECK_PATH:file},timeout:5000,windowsHide:true,stdio:'ignore',
  });
}

function protectedPath(file, directory, platform) {
  const info = fs.lstatSync(file);
  if (fs.realpathSync(file) !== file || info.isSymbolicLink() ||
      (directory ? !info.isDirectory() : !info.isFile() || info.size > 65536)) throw new Error(invalid);
  if (platform === 'win32') checkWindowsAccess(file);
  else if (info.uid !== process.getuid() || info.mode & 0o077) throw new Error(invalid);
}

function ip(value, family) {
  if (net.isIP(value) !== family || (value.includes('%') || (family === 6 && !/^[23][0-9a-f]{3}:/i.test(value)))) throw new Error(invalid);
  return family === 6 ? new URL(`http://[${value}]`).hostname.slice(1,-1) : value;
}
function port(value) {
  if (!Number.isInteger(value) || value < 1 || value > 65535) throw new Error(invalid);
  return value;
}
function list(value, validate) {
  if (!Array.isArray(value) || value.length > 1024 || value.some(item => !validate(item))) throw new Error(invalid);
  return [...new Set(value)];
}
function domain(value) {
  return typeof value === 'string' && value.length <= 253 &&
    /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(value);
}
function cidr(value) {
  if (typeof value !== 'string') return false;
  const [address, bits, extra] = value.split('/');
  const family = net.isIP(address);
  return family && !address.includes('%') && extra === undefined && /^\d{1,3}$/.test(bits) && Number(bits) <= (family === 6 ? 128 : 32);
}
function hostKey(value) {
  if (typeof value !== 'string' || !/^ssh-ed25519 [A-Za-z0-9+/]{68}$/.test(value)) throw new Error(invalid);
  const data = Buffer.from(value.split(' ')[1],'base64');
  if (data.length !== 51 || data.readUInt32BE(0) !== 11 ||
      data.toString('ascii',4,15) !== 'ssh-ed25519' || data.readUInt32BE(15) !== 32) throw new Error(invalid);
  return value;
}

function loadForceConfig(root, exit, platform) {
  const folder = path.join(root,'force-ipv6');
  const file = path.join(folder,'config.json');
  if (!fs.existsSync(file)) throw new Error(missing);
  try {
    protectedPath(folder,true,platform);
    protectedPath(file,false,platform);
    const data = JSON.parse(fs.readFileSync(file,'utf8'));
    if (data.version !== 1) throw new Error(invalid);
    const entry = data.exits?.[exit];
    if (!entry) throw new Error(missing);
    if (typeof entry.username !== 'string' || !/^[a-z_][a-z0-9_.-]{0,63}$/i.test(entry.username) ||
        typeof entry.identityFile !== 'string' || !/^[a-z0-9][a-z0-9_.-]{0,63}$/i.test(entry.identityFile) ||
        /^(?:config\.json|CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)/i.test(entry.identityFile) ||
        entry.identityFile.endsWith('.')) throw new Error(invalid);
    const identity = path.join(folder,entry.identityFile);
    const keyReady = fs.existsSync(identity);
    if (keyReady) protectedPath(identity,false,platform);
    const rules = data.direct;
    return {
      folder, identity, keyReady, exit, name:exits[exit],
      host:ip(entry.host,6), sshPort:port(entry.sshPort), username:entry.username, hostKey:hostKey(entry.hostKey),
      remotePort:exit==='connect' ? port(entry.remotePort) : undefined,
      expected4:exit==='connect' && entry.expected4===undefined ? undefined : ip(entry.expected4,4),
      expected6:exit==='dualStack' ? ip(entry.expected6,6) : undefined,
      routeProbe4:platform==='win32' ? ip(entry.routeProbe4,4) : undefined,
      routeProbe6:platform==='win32' ? ip(entry.routeProbe6,6) : undefined,
      resolver:ip(entry.resolver,4),
      direct:{cidrs:list(rules.cidrs,cidr), domains:list(rules.domains,domain), suffixes:list(rules.suffixes,domain)},
    };
  } catch (error) {
    throw new Error(error.message === missing ? missing : invalid);
  }
}

module.exports = {loadForceConfig, protectedPath, exits, missing};
