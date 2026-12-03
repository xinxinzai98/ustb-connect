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
dns_requested=$(jq -r '.campus_dns // false' "$catalog") || return 1
if [ "$dns_requested" = true ] && [ ! -e /etc/a4-campus-egress/disabled ]; then
    if [ ! -e "$dns_file" ]; then
        dns_temp=$(mktemp "$dns_file.XXXXXX") || return 1
        if ! cp "$dns_template" "$dns_temp" || ! mv "$dns_temp" "$dns_file"; then
            rm -f "$dns_temp"
            return 1
        fi
        dns_changed=added
    fi
elif [ -e "$dns_file" ]; then
    mv "$dns_file" "$dns_disabled" || return 1
    dns_changed=removed
fi
if [ "$dns_changed" != 0 ]; then
    if ! dnsmasq --test --conf-file=/var/etc/dnsmasq.conf || ! /etc/init.d/dnsmasq restart; then
        case "$dns_changed" in
            added) rm -f "$dns_file" || echo 'Could not remove new DNS configuration' >&2;;
            removed) mv "$dns_disabled" "$dns_file" || echo 'Could not restore previous DNS configuration' >&2;;
        esac
        /etc/init.d/dnsmasq restart || echo 'Could not restart DNS after rollback' >&2
        return 1
    fi
fi
'''
PRELUDE = '''set -eu
umask 077
exec 8>/var/lock/a4-campus-control.lock
flock -w 10 8
catalog=/etc/a4-campus-egress/targets.json
test -f "$catalog" && test ! -L "$catalog"
test "$(ls -ldn "$catalog" | awk '{print $1 ":" $3}')" = '-rw-------:0'
jq -e '.version == 1 and (.sites | type == "array")' "$catalog" >/dev/null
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
    if (not isinstance(data, dict) or type(data.get('version')) is not int
            or data['version'] != 1 or not isinstance(data.get('sites'), list)):
        raise ValueError('Expected version=1 and sites array')
    if data.get('relay_source') is not None:
        if not isinstance(data['relay_source'], str):
            raise ValueError('relay_source must be an IPv4 string')
        ipaddress.IPv4Address(data['relay_source'])
    if not isinstance(data.get('campus_dns', False), bool):
        raise ValueError('campus_dns must be boolean')
    upstreams = data.get('dns6_upstreams', [])
    if not isinstance(upstreams, list) or (upstreams and not data.get('campus_dns')):
        raise ValueError('IPv6 DNS correction requires campus_dns and a list of upstreams')
    for address in upstreams:
        if not isinstance(address, str):
            raise ValueError('DNS upstreams must be IPv6 strings')
        ipaddress.IPv6Address(address)
    ids = set()
    for site in data['sites']:
        if not isinstance(site['enabled'], bool) or site['exit'] != '北京本部':
            raise ValueError('Expected boolean enabled and the supported campus exit')
        if (not isinstance(site['id'], str) or not site['id'] or site['id'] in ids
                or not isinstance(site['name'], str) or not site['name']):
            raise ValueError('Site id must be nonempty and unique; name is required')
        ids.add(site['id'])
        for key, version in [('ipv4', 4), ('ipv6_fallback', 6)]:
            if not isinstance(site[key], list):
                raise ValueError(f'{key} must be a list')
            for prefix in site[key]:
                if not isinstance(prefix, str):
                    raise ValueError('Target prefixes must be strings')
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
    pins_option = json.dumps(str(pins).replace('%', '%%'), ensure_ascii=False)
    return ['ssh', '-F', '/dev/null', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
            '-o', f'UserKnownHostsFile={pins_option}', '-o', 'GlobalKnownHostsFile=/dev/null',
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
previous=$(mktemp /etc/a4-campus-egress/previous.XXXXXX)
trap 'rm -f "$temporary" "$previous"' EXIT
cp -p "$catalog" "$previous"
mv "$previous" /etc/a4-campus-egress/targets.previous.json
mv "$temporary" "$catalog"
if ! /usr/sbin/a4-campus-egress apply || ! dns_sync; then
    if ! cp -p /etc/a4-campus-egress/targets.previous.json "$temporary" || ! mv "$temporary" "$catalog"; then
        echo 'Previous catalog could not be restored; backup retained' >&2
        exit 1
    fi
    /usr/sbin/a4-campus-egress apply && dns_sync || echo 'Previous configuration could not be reapplied' >&2
    exit 1
fi
sync
''' + STATUS


def command_for(action):
    if action == 'status':
        return 'set -eu\n' + STATUS
    if action == 'rollback':
        return 'exec /bin/sh /etc/a4-campus-egress/rollback-to-runtime.sh\n'
    if action == 'disable':
        return PRELUDE + '''disabled=/etc/a4-campus-egress/disabled
was_disabled=0
[ ! -e "$disabled" ] || was_disabled=1
touch "$disabled"
if ! dns_sync; then
    if [ "$was_disabled" = 0 ]; then rm -f "$disabled"; fi
    exit 1
fi
/etc/init.d/a4-campus-egress disable
/etc/init.d/a4-campus-egress stop
sync
''' + STATUS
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
