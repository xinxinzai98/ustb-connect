#!/usr/bin/env python3
"""Candidate: normal mv6 association only, disabled until separately approved."""
import argparse
import contextlib
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import time
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from types import SimpleNamespace

def read_private(path, optional=False):
    path = Path(path)
    try:
        info = path.lstat()
    except FileNotFoundError:
        if optional:
            return {}
        raise ValueError("Missing protected NAS deployment configuration") from None
    if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("Configuration must be a root-owned regular file with mode 0600")
    data = json.loads(path.read_text())
    if not isinstance(data, dict):
        raise ValueError("Expected a configuration object")
    return data

def deployment(path):
    values = read_private(path)
    try:
        fields = {}
        for key in ('NAS', 'ORIGINAL', 'ECHO'):
            fields[key] = str(ipaddress.IPv6Address(values[key]))
        for key in ('CAMPUS4', 'LAN4'):
            fields[key] = str(ipaddress.IPv4Address(values[key]))
        for key, pattern in {'UID_HASH':r'[0-9a-f]{64}', 'DEVICE':r'[a-zA-Z0-9_.-]{1,63}',
                             'INTERFACE':r'[a-zA-Z0-9_.-]{1,15}', 'MAC':r'(?:[0-9a-f]{2}:){5}[0-9a-f]{2}'}.items():
            if not re.fullmatch(pattern, values[key]) or values[key].startswith('-'):
                raise ValueError
            fields[key] = values[key]
        if fields['NAS'] == fields['ORIGINAL']:
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise ValueError("Invalid NAS deployment fields") from None
    return SimpleNamespace(**fields)

PORTAL6='2001:da8:ad:3212::3'


def checked_redirect(location, config):
    uri=urlsplit(location.strip())
    if (uri.scheme!='http' or uri.hostname!='202.204.48.82' or uri.port not in (None,80)
            or uri.path!='/1.htm' or uri.username is not None or uri.password is not None or uri.fragment):
        raise ValueError('Unexpected campus redirect target')
    pairs=parse_qsl(uri.query,keep_blank_values=True)
    if any(k not in ('mv6','url') for k,v in pairs) or sum(k=='mv6' for k,v in pairs)!=1:
        raise ValueError('Unexpected campus redirect fields')
    raw=next(v for k,v in pairs if k=='mv6')
    address=ipaddress.IPv6Address(raw) if ':' in raw else ipaddress.IPv6Address(int(raw,16)) if re.fullmatch('[0-9A-Fa-f]{32}',raw) else None
    if address!=ipaddress.IPv6Address(config.NAS):raise ValueError('Redirect does not name the owned NAS')
    original=ipaddress.IPv6Address(config.ORIGINAL)
    replacement=original.exploded if ':' in raw else '{:032x}'.format(int(original))
    restore=urlunsplit((uri.scheme,uri.netloc,uri.path,urlencode([(k,replacement if k=='mv6' else v) for k,v in pairs]),''))
    return location.strip(),restore


def own_session(sample, config, allow_nas=False):
    c=sample['campus']
    allowed={ipaddress.IPv6Address(config.ORIGINAL)}
    if allow_nas:allowed.add(ipaddress.IPv6Address(config.NAS))
    try:bound=ipaddress.IPv6Address(c.get('v6ip',''))
    except ValueError:return False
    return c.get('result')==1 and c.get('v4ip')==config.CAMPUS4 and c.get('uid_hash')==config.UID_HASH and bound in allowed


class Transport:
    def __init__(self, config, allow_send=False):
        self.config=config;self.allow_send=allow_send

    def curl(self, args):
        p=subprocess.run(['curl','--disable','--noproxy','*','--connect-timeout','2','--max-time','5','--max-filesize','262144','-fsS']+args,capture_output=True,timeout=8)
        if p.returncode:raise RuntimeError('Network probe failed (curl {})'.format(p.returncode))
        return p.stdout

    def echo(self, original=False):
        args=['-6','--interface',self.config.NAS,'--resolve','v6.ident.me:443:['+self.config.ECHO+']']
        if original:args+=['--local-port','17401-17449']
        try:data=self.curl(args+['https://v6.ident.me/']).decode().strip()
        except (RuntimeError,subprocess.SubprocessError,UnicodeError):return False
        try:return ipaddress.IPv6Address(data)==ipaddress.IPv6Address(self.config.ORIGINAL if original else self.config.NAS)
        except ValueError:return False

    def sample(self):
        raw=self.curl(['-4','--interface',self.config.LAN4,'http://202.204.48.66/drcom/chkstatus?callback=dr1002&jsVersion=4.1&lang=zh']).decode('gb18030')
        match=re.fullmatch(r'\s*dr1002\s*\((\{.*\})\)\s*;*\s*',raw,re.S)
        if not match:raise ValueError('Unknown campus status frame')
        data=json.loads(match[1])
        campus={key:data.get(key) for key in ('result','v4ip','v6ip')}
        campus['uid_hash']=hashlib.sha256(str(data.get('uid','')).encode()).hexdigest()
        return {'campus':campus,'original':self.echo(True),'NAS':self.echo(False)}

    def redirect(self):
        raw=self.curl(['-6','--interface',self.config.NAS,'--resolve','login.ustb.edu.cn:80:['+PORTAL6+']','-D','-','-o','/dev/null','http://login.ustb.edu.cn/1.htm']).decode('iso8859-1')
        targets=re.findall(r'(?im)^Location:\s*([^\r\n]+)',raw)
        if len(targets)!=1:raise ValueError('No unique current campus redirect')
        return targets[0]

    def link(self, target):
        if not self.allow_send:raise PermissionError('Association disabled in probe-only mode')
        self.curl(['-4','--interface',self.config.LAN4,'-o','/dev/null',target])


class Controller:
    def __init__(self, transport, state, save, config, enabled=False):
        self.config=config
        self.transport=transport;self.state=state;self.save=save;self.enabled=enabled

    def status(self, value):
        return {'status':value,'NAS_associations':self.state.get('NAS_associations',0),'restores':self.state.get('restores',0)}

    def reset_failures(self):
        self.state['failures']=0;self.state.pop('last_failure_at',None)

    def observe(self):
        try:return self.transport.sample()
        except Exception:
            self.reset_failures()
            raise

    def step(self, now):
        if self.state.get('blocked'):return self.status('ManualReviewRequired')
        before=self.observe()
        if not own_session(before,self.config):
            self.reset_failures();return self.status('OriginalBindingProtected')
        if not before['original']:
            self.reset_failures();return self.status('OriginalEgressUnavailable')
        if before['NAS']:
            self.reset_failures()
            return self.status('Online')
        previous=self.state.get('last_failure_at')
        if previous is None or not 0<=now-previous<=180:self.reset_failures()
        self.state['failures']=self.state.get('failures',0)+1
        self.state['last_failure_at']=now
        if not self.enabled:return self.status('AuthenticationDisabled')
        if self.state['failures']<3:return self.status('ConfirmingNASFailure')
        if now-self.state.get('last_attempt',0)<3600:return self.status('AssociationCooldown')
        target,restore=checked_redirect(self.transport.redirect(),self.config)
        fresh=self.observe()
        if not own_session(fresh,self.config) or not fresh['original']:
            self.reset_failures();return self.status('CampusSessionChanged')
        if fresh['NAS']:
            self.reset_failures()
            return self.status('Online')
        # Persist before any request: restarting cannot silently bypass the hourly cap.
        self.state.update(last_attempt=now,NAS_associations=1,restores=0,blocked=True)
        self.save(self.state)
        try:self.transport.link(target)
        except Exception:
            self.state['request_outcome_unknown']=True
        after=self.observe()
        if own_session(after,self.config) and after['original'] and after['NAS']:
            self.reset_failures();self.state.pop('blocked',None);self.save(self.state)
            return self.status('NASAssociated')
        # A failed or uncertain attempt is never retried automatically.
        self.state['blocked']=True;self.save(self.state)
        for i in range(2):
            if own_session(after,self.config) and after['original']:break
            if not own_session(after,self.config,allow_nas=True):break
            self.state['restores']+=1;self.save(self.state)
            try:self.transport.link(restore)
            except Exception:pass
            after=self.observe()
        return self.status('StoppedAfterRecoveryCheck')


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('mode',choices=['check','probe-only','cycle','run'])
    parser.add_argument('--deployment',default='/usr/local/etc/owner-nas6-link/deployment.json')
    parser.add_argument('--policy',default='/usr/local/etc/owner-nas6-link/policy.json')
    parser.add_argument('--state',default='/usr/local/etc/owner-nas6-link/state.json')
    args=parser.parse_args()
    if os.geteuid()!=0:
        raise SystemExit('Wrong privilege')
    try:
        config = deployment(args.deployment)
        policy = read_private(args.policy, optional=True)
    except (OSError, ValueError) as exc:
        raise SystemExit(str(exc)) from None
    if socket.gethostname()!=config.DEVICE or Path('/sys/class/net',config.INTERFACE,'address').read_text().strip()!=config.MAC:
        raise SystemExit('Wrong configured device')
    if args.mode=='check':
        print('NAS deployment configuration valid')
        return
    enabled=args.mode!='probe-only' and policy.get('enabled') is True and policy.get('accept_short_ipv6_impact') is True and bool(policy.get('human_approval_reference'))
    state_path=Path(args.state)
    state_path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    state_dir=state_path.parent.lstat()
    if not stat.S_ISDIR(state_dir.st_mode) or state_dir.st_uid!=0 or stat.S_IMODE(state_dir.st_mode)!=0o700:
        raise SystemExit('NAS state directory must be root-owned with mode 0700')
    lock_context=contextlib.nullcontext() if args.mode=='probe-only' else state_path.with_suffix('.lock').open('w')
    with lock_context as lock:
        if lock is not None:
            try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:raise SystemExit('Another cycle is active')
        state=read_private(state_path, optional=True)
        def save(value):
            temporary=state_path.with_suffix('.new')
            temporary.write_text(json.dumps(value)+'\n');temporary.chmod(0o600);temporary.replace(state_path)
        controller=Controller(Transport(config,enabled),state,save,config,enabled)
        while True:
            try:result=controller.step(int(time.time()))
            except Exception as exc:result={'status':'ProbeUnknown','error_class':type(exc).__name__}
            if args.mode!='probe-only':
                state.update(last_status=result['status'],last_observed_at=int(time.time()));save(state)
            print(json.dumps(result),flush=True)
            if args.mode!='run':break
            time.sleep(60)


if __name__=='__main__':
    os.umask(0o077)
    main()
