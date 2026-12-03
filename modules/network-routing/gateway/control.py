"""Manage the A4 component over explicit, pinned OpenSSH access."""
import argparse
import base64
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

DNS_SYNC = '''
dns_file=/etc/dnsmasq.d/a4-campus-upstream.conf
dns_template=/etc/a4-campus-egress/campus-upstream.conf
dns_disabled=/etc/a4-campus-egress/campus-upstream.disabled
dns_changed=0
if [ "$(jq -r '.campus_dns // false' "$catalog")" = true ] && [ ! -e /etc/a4-campus-egress/disabled ]; then
    if [ ! -e "$dns_file" ]; then cp "$dns_template" "$dns_file"; dns_changed=1; fi
elif [ -e "$dns_file" ]; then
    mv "$dns_file" "$dns_disabled"; dns_changed=1
fi
if [ "$dns_changed" = 1 ]; then
    if ! dnsmasq --test --conf-file=/var/etc/dnsmasq.conf || ! /etc/init.d/dnsmasq restart; then
        if [ -e "$dns_file" ]; then rm -f "$dns_file"; else mv "$dns_disabled" "$dns_file"; fi
        /etc/init.d/dnsmasq restart || :
        return 1
    fi
fi
'''
PRELUDE = '''set -eu
umask 077
catalog=/etc/a4-campus-egress/targets.json
test -f "$catalog" && test ! -L "$catalog"
test "$(ls -ldn "$catalog" | awk '{print $1 ":" $3}')" = '-rw-------:0'
jq -e '.version == 1 and (.sites | type == "array")' "$catalog" >/dev/null
exec 8>/var/lock/a4-campus-control.lock
flock -w 10 8
dns_sync() {
''' + DNS_SYNC + '\n}\n'
STATUS = '/usr/sbin/a4-campus-egress status\n'


def private_file(path):
    path = Path(path).absolute()
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError('Expected a private regular file owned by the current user')
    return path


def validate(path):
    data = json.loads(private_file(path).read_text())
    if data.get('version') != 1 or not isinstance(data.get('sites'), list):
        raise ValueError('Expected version=1 and sites array')
    if data.get('relay_source') is not None:
        ipaddress.IPv4Address(data['relay_source'])
    if not isinstance(data.get('campus_dns', False), bool):
        raise ValueError('campus_dns must be boolean')
    upstreams = data.get('dns6_upstreams', [])
    if not isinstance(upstreams, list) or (upstreams and not data.get('campus_dns')):
        raise ValueError('IPv6 DNS correction requires campus_dns and a list of upstreams')
    for address in upstreams:
        ipaddress.IPv6Address(address)
    ids = set()
    for site in data['sites']:
        if not isinstance(site['enabled'], bool) or site['exit'] != '北京本部':
            raise ValueError('Expected boolean enabled and the supported campus exit')
        if not isinstance(site['id'], str) or not site['id'] or site['id'] in ids or not site['name']:
            raise ValueError('Site id must be nonempty and unique; name is required')
        ids.add(site['id'])
        for key, version in [('ipv4', 4), ('ipv6_fallback', 6)]:
            if not isinstance(site[key], list):
                raise ValueError(f'{key} must be a list')
            for prefix in site[key]:
                network = ipaddress.ip_network(prefix, strict=True)
                if network.version != version or network.prefixlen == 0 or str(network) != prefix:
                    raise ValueError('Invalid or noncanonical target prefix')
    return data


def ssh_arguments(profile):
    value = json.loads(private_file(profile).read_text())
    host = value['host']
    if not isinstance(host, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.:-]{0,252}', host):
        raise ValueError('Invalid SSH host')
    user = value['user']
    if not isinstance(user, str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_.-]{0,63}', user):
        raise ValueError('Invalid SSH user')
    port = value.get('port', 22)
    if type(port) is not int or not 0 < port <= 65535:
        raise ValueError('Invalid SSH port')
    identity = private_file(value['identity'])
    pins = private_file(value['known_hosts'])
    return ['ssh', '-F', '/dev/null', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
            '-o', f'UserKnownHostsFile={json.dumps(str(pins))}', '-o', 'GlobalKnownHostsFile=/dev/null',
            '-o', 'IdentitiesOnly=yes', '-o', 'IdentityAgent=none', '-o', 'UpdateHostKeys=no',
            '-o', 'ConnectTimeout=8', '-i', str(identity), '-p', str(port), '-l', user,
            '--', host, '/bin/sh -s']


def apply_command(data):
    encoded = base64.b64encode(json.dumps(data, ensure_ascii=False).encode()).decode()
    return PRELUDE + f'''
temporary=$(mktemp /etc/a4-campus-egress/targets.XXXXXX)
trap 'rm -f "$temporary"' EXIT
printf '%s' '{encoded}' | base64 -d > "$temporary"
test -x /usr/sbin/a4-campus-egress
cp -p "$catalog" /etc/a4-campus-egress/targets.previous.json
mv "$temporary" "$catalog"
if ! /usr/sbin/a4-campus-egress apply || ! dns_sync; then
    cp -p /etc/a4-campus-egress/targets.previous.json "$catalog"
    /usr/sbin/a4-campus-egress apply && dns_sync || echo 'Previous configuration could not be reapplied' >&2
    exit 1
fi
sync
''' + STATUS


def command_for(action):
    if action == 'status':
        return 'set -eu\n' + STATUS
    if action == 'rollback':
        return PRELUDE + 'exec /bin/sh /etc/a4-campus-egress/rollback-to-runtime.sh\n'
    if action == 'disable':
        return PRELUDE + ('touch /etc/a4-campus-egress/disabled\n'
                          '/etc/init.d/a4-campus-egress disable\n/etc/init.d/a4-campus-egress stop\n'
                          'dns_sync\nsync\n') + STATUS
    if action == 'enable':
        return PRELUDE + ('''rm -f /etc/a4-campus-egress/disabled
if ! /etc/init.d/a4-campus-egress start || ! dns_sync || ! /etc/init.d/a4-campus-egress enable; then
    touch /etc/a4-campus-egress/disabled
    /etc/init.d/a4-campus-egress disable || :
    /etc/init.d/a4-campus-egress stop || :
    dns_sync || :
    exit 1
fi
sync
''') + STATUS
    raise ValueError('Unknown action')


def main(argv=None, run=subprocess.run):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['validate','status','apply','disable','enable','restore','restore-am','rollback'])
    parser.add_argument('--targets', type=Path, default=Path('targets.json'))
    parser.add_argument('--backup', type=Path)
    parser.add_argument('--ssh-config', type=Path)
    args = parser.parse_args(argv)
    try:
        if args.action == 'validate':
            print(f"Validated {len(validate(args.targets)['sites'])} site groups")
            return 0
        if args.ssh_config is None:
            raise ValueError('Remote maintenance requires --ssh-config')
        if args.action in ('apply','restore','restore-am'):
            path = args.targets if args.action == 'apply' else args.backup
            if path is None:
                raise ValueError('restore requires an explicit --backup catalog')
            command = apply_command(validate(path))
        else:
            command = command_for(args.action)
        result = run(ssh_arguments(args.ssh_config), input=command, text=True, timeout=120)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        print(f'campus-egress: {exc}', file=sys.stderr)
        return 2
    return result.returncode if result.returncode >= 0 else 128-result.returncode


if __name__ == '__main__':
    raise SystemExit(main())
