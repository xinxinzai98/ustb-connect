"""Offline deployment and operator-control regressions."""
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr

import control

ROOT = Path(__file__).resolve().parent
MOCK = r"""
id() { printf '0\n'; }
ls() { command ls "$@" | awk '{$3=0; print}'; }
ip() {
    printf '%s\n' "$*" >> "$TRACE"
    case "$*" in
        '-4 addr show dev br-lan') printf '    inet 192.0.2.1/24 scope global\n';;
        '-6 rule del '*) return 1;;
    esac
}
iptables() { printf 'iptables %s\n' "$*" >> "$TRACE"; return 1; }
ip6tables() { printf 'ip6tables %s\n' "$*" >> "$TRACE"; return 1; }
"""


class MigrationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)

    def private(self, name, text):
        target = self.path / name
        target.write_text(text)
        target.chmod(0o600)
        return target

    def shell(self, name, action, filesystem=False):
        source = (ROOT / name).read_text()
        if filesystem:
            source = source.replace('/etc/a4-campus6', str(self.path)).replace(
                'state=/tmp/a4-campus6', 'state=' + shlex.quote(str(self.path / 'state')))
            source = source.replace('/tmp/upinit_finished', str(self.path / 'ready'))
        return subprocess.run(['/bin/sh','-c',MOCK + '\n' + source,'fixture',action],
                              env={**os.environ, 'TRACE':str(self.path/'trace'),
                                   'CAMPUS_EGRESS_LIB_DIR':str(ROOT), 'CAMPUS_EGRESS_CONFIG_DIR':str(self.path)},
                              capture_output=True,text=True,timeout=5)

    def test_shell_entry_points_fail_before_system_commands_without_scope(self):
        for script,action in [
            ('a4-campus-egress','apply'), ('a4-campus6','apply'), ('b8-campus6','apply'),
            ('beijing-b8-campus6','apply'), ('beijing-lan-nat66','apply'),
            ('beijing-mv6-lan-guard.sh','apply'), ('owner-campus6-link','probe'),
            ('owner-nas-ipv6.sh','apply'), ('owner-nas6-link.sh','start'),
            ('pgy-campus6','apply'), ('rollback-to-runtime.sh','apply'),
        ]:
            with self.subTest(script=script):
                result = self.shell(script,action)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('missing or unprotected configuration',result.stderr)
                self.assertFalse((self.path/'trace').exists())

    def test_a4_apply_and_remove_use_only_configured_routes(self):
        example = (ROOT/'examples/a4-campus6.conf.example').read_text()
        self.private('a4-campus6.conf',example)
        self.private('installed','wrong-marker\n')
        self.private('ready','')
        self.private('targets.txt','2001:db8:1234:4::80/128\n')
        result = self.shell('a4-campus6','apply',filesystem=True)
        self.assertIn('deployment marker mismatch',result.stderr)
        self.assertFalse((self.path/'trace').exists())
        self.private('installed','example-router\n')
        result = self.shell('a4-campus6','apply',filesystem=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('route replace table 60070 2001:db8:1234:4::80/128 via fe80::2', (self.path/'trace').read_text())
        result = self.shell('a4-campus6','remove',filesystem=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('route del table 60070 2001:db8:1234:4::80/128 via fe80::2', (self.path/'trace').read_text())

    def test_malformed_config_never_runs_commands(self):
        self.private('a4-campus6.conf','marker=example-router\npeer=::::\nlan_ip=192.0.2.1/24\n')
        result = self.shell('a4-campus6','apply',filesystem=True)
        self.assertIn('invalid peer',result.stderr)
        self.assertFalse((self.path/'trace').exists())

    def test_all_shell_examples_match_their_entry_point_schema(self):
        schemas = {}
        for script in ROOT.iterdir():
            if not script.is_file():
                continue
            for line in script.read_text().splitlines():
                match = re.match(r'\s*ge_load (\S+) (.+)$', line)
                if match:
                    schemas[match[1]] = match[2]
        self.assertEqual(len(schemas), 11)
        for stem, fields in schemas.items():
            with self.subTest(config=stem):
                text = (ROOT/'examples'/(stem+'.conf.example')).read_text()
                self.private(stem+'.conf', text)
                invocation = MOCK + '\nset -eu\n. "$1"\nge_load "$2" ' + fields
                result = subprocess.run(['/bin/sh','-c',invocation,'fixture',str(ROOT/'config.sh'),stem],
                                        env={**os.environ,'CAMPUS_EGRESS_CONFIG_DIR':str(self.path)},
                                        capture_output=True,text=True,timeout=5)
                self.assertEqual(result.returncode,0,result.stderr)

    def test_operator_commands_use_pins_and_propagate_remote_failure(self):
        identity = self.private('fixture-key','synthetic fixture')
        known = self.private('fixture-known-hosts','synthetic fixture')
        profile = self.private('ssh.json',json.dumps({'host':'gateway.example.net','user':'example_admin',
                                                       'identity':str(identity),'known_hosts':str(known)}))
        targets = self.private('targets.json',(ROOT/'examples/targets.example.json').read_text())
        calls = []

        def simulated_ssh(args, **kwargs):
            calls.append((args,kwargs['input']))
            return subprocess.CompletedProcess(args, 29)

        self.assertEqual(control.main(['apply','--targets',str(targets),'--ssh-config',str(profile)],run=simulated_ssh),29)
        args, script = calls[0]
        self.assertIn('StrictHostKeyChecking=yes', args)
        self.assertIn('GlobalKnownHostsFile=/dev/null', args)
        self.assertIn('targets.previous.json',script)
        self.assertIn('|| ! dns_sync',script)
        subprocess.run(['/bin/sh','-n'],input=script,text=True,check=True)
        for action in ['status','enable','disable','rollback']:
            subprocess.run(['/bin/sh','-n'],input=control.command_for(action),text=True,check=True)

    def test_b8_requires_targets_and_normalizes_scope_and_mac(self):
        example = (ROOT/'examples/b8-campus6.conf.example').read_text()
        text = re.sub(r'^targets=.*$', 'targets=   ', example, flags=re.M)
        self.private('b8-campus6.conf', text)
        rejected = self.shell('b8-campus6', 'apply')
        self.assertIn('invalid targets', rejected.stderr)
        self.assertFalse((self.path/'trace').exists())
        text = re.sub(r'^prefix=.*$', 'prefix=2001:0DB8::/64', example, flags=re.M)
        text = re.sub(r'^mac=.*$', 'mac=02:00:00:00:00:AB', text, flags=re.M)
        self.private('b8-campus6.conf', text)
        source = (ROOT/'b8-campus6').read_text().split('umask 077', 1)[0]
        source += """
test "$prefix" = 2001:db8::/64
test "$mac" = 02:00:00:00:00:ab
ge_contains6 "$prefix" 2001:db8::123
! ge_contains6 "$prefix" 2001:db8:0:1::123
! ge_value network6 2001:db8::1/64
! ge_value network6 fd00::/64
"""
        result = subprocess.run(['/bin/sh', '-c', MOCK + source],
                                env={**os.environ, 'CAMPUS_EGRESS_LIB_DIR':str(ROOT),
                                     'CAMPUS_EGRESS_CONFIG_DIR':str(self.path)},
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_ssh_expands_known_hosts_path_without_connecting(self):
        identity = self.private('fixture-key', 'synthetic fixture')
        known = self.private('中文 %h "pins" file', 'synthetic fixture')
        profile = self.private('ssh.json', json.dumps({
            'host':'192.0.2.9', 'user':'example_admin', 'identity':str(identity), 'known_hosts':str(known),
        }))
        args = control.ssh_arguments(profile)
        result = subprocess.run([args[0], '-G', *args[1:]], capture_output=True,
                                text=True, check=True, timeout=5)
        self.assertIn('userknownhostsfile ' + str(known), result.stdout.splitlines())
        self.assertIn('stricthostkeychecking true', result.stdout.splitlines())

    def test_validate_rejects_boolean_version_wrong_name_and_integer_addresses(self):
        original = (ROOT/'examples/targets.example.json').read_text()
        for field, value, site in [('version', True, False), ('name', 42, True),
                                   ('relay_source', 123, False), ('dns6_upstreams', [1], False),
                                   ('ipv4', [1], True)]:
            with self.subTest(field=field):
                data = json.loads(original)
                data['campus_dns'] = True
                (data['sites'][0] if site else data)[field] = value
                target = self.private('targets.json', json.dumps(data))
                with self.assertRaises(ValueError):
                    control.validate(target)

    def operator_script(self, script):
        destinations = {
            '/etc/a4-campus-egress':'', '/var/lock/a4-campus-control.lock':'/control.lock',
            '/usr/sbin/a4-campus-egress':'/runtime', '/etc/init.d/a4-campus-egress':'/init',
            '/etc/dnsmasq.d/a4-campus-upstream.conf':'/upstream.conf',
            '/var/etc/dnsmasq.conf':'/dnsmasq.conf', '/etc/init.d/dnsmasq':'/restart',
            '/etc/firewall.user':'/firewall.user', '/tmp/a4-campus-rollback':'/rollback',
            '/var/run/a4-campus-egress.stopped':'/stopped', '/etc/hotplug.d/iface/99-a4-campus-egress':'/hotplug',
        }
        for old, suffix in destinations.items():
            script = script.replace(old, str(self.path) + suffix)
        return script

    def run_operator(self, script, standins='', **env):
        return subprocess.run(['/bin/sh', '-c', MOCK + standins + '\n' + self.operator_script(script)],
                              env={**os.environ, 'TRACE':str(self.path/'trace'), **env},
                              capture_output=True, text=True, timeout=5)

    def executable(self, name, body):
        target = self.private(name, '#!/bin/sh\n' + body)
        target.chmod(0o700)
        return target

    def test_dns_write_failures_are_errors_even_in_conditionals(self):
        incoming = {'version':1, 'sites':[], 'campus_dns':True}
        previous = {**incoming, 'campus_dns':False}
        self.executable('runtime', 'exit 0\n')
        self.private('campus-upstream.conf', 'fixture')
        for command in ('cp', 'mv'):
            with self.subTest(command=command):
                self.private('targets.json', json.dumps(previous))
                self.private('trace', '')
                (self.path/'upstream.conf').unlink(missing_ok=True)
                standins = command + '() { case "$2" in *upstream.conf.*|*"/upstream.conf") return 5;; esac; command '+command+' "$@"; }\n'
                result = self.run_operator(control.apply_command(incoming), standins)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(json.loads((self.path/'targets.json').read_text()), previous)
                self.assertFalse((self.path/'upstream.conf').exists())
                self.assertFalse(list(self.path.glob('upstream.conf.*')))

    def test_dns_restart_failure_leaves_disable_unapplied(self):
        self.private('targets.json', '{"version":1,"sites":[],"campus_dns":true}')
        self.private('upstream.conf', 'original upstream')
        self.executable('init', 'printf "unexpected init\\n" >> "$TRACE"\n')
        self.executable('restart', 'printf "restart\\n" >> "$TRACE"\nexit 1\n')
        result = self.run_operator(control.command_for('disable'), 'dnsmasq() { return 0; }\n')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual((self.path/'upstream.conf').read_text(), 'original upstream')
        self.assertFalse((self.path/'disabled').exists())
        self.assertEqual((self.path/'trace').read_text().splitlines(), ['restart', 'restart'])

    def test_apply_restore_and_direct_runtime_rollback_share_lock(self):
        previous = {'version':1, 'sites':[]}
        self.private('targets.json', json.dumps(previous))
        self.executable('runtime', 'printf "unexpected runtime\\n" >> "$TRACE"\n')
        lock = self.private('control.lock', '')
        self.private('rollback-to-runtime.conf', (ROOT/'examples/rollback-to-runtime.conf.example').read_text())
        direct = (ROOT/'rollback-to-runtime.sh').read_text()
        standins = 'flock() { command flock -n "$3"; }\n'
        identity = self.private('fixture-key', 'synthetic fixture')
        known = self.private('fixture-known-hosts', 'synthetic fixture')
        profile = self.private('ssh.json', json.dumps({
            'host':'192.0.2.9', 'user':'example_admin', 'identity':str(identity), 'known_hosts':str(known),
        }))
        source = self.private('local-targets.json', json.dumps(previous))
        env = {'CAMPUS_EGRESS_LIB_DIR':str(ROOT), 'CAMPUS_EGRESS_CONFIG_DIR':str(self.path)}

        def locked_ssh(args, *, input, **kwargs):
            script = direct if input == control.command_for('rollback') else input
            return self.run_operator(script, standins, **env)

        for action, options in [('apply', ['--targets', str(source)]),
                                ('restore', ['--backup', str(source)]), ('rollback', [])]:
            with self.subTest(action=action), lock.open() as occupied:
                fcntl.flock(occupied, fcntl.LOCK_EX)
                status = control.main([action, '--ssh-config', str(profile), *options], run=locked_ssh)
                self.assertEqual(status, 1)
                self.assertFalse((self.path/'trace').exists())
                self.assertFalse((self.path/'targets.previous.json').exists())

    def test_runtime_rollback_restores_firewall_and_flags_on_route_failure(self):
        self.private('targets.json', '{"version":1,"sites":[],"campus_dns":false}')
        self.private('rollback-to-runtime.conf', (ROOT/'examples/rollback-to-runtime.conf.example').read_text())
        (self.path/'backup').mkdir()
        original = 'fixture installed firewall'
        self.private('firewall.user', original)
        self.private('backup/firewall.user', 'fixture legacy firewall')
        self.private('backup/firewall-installed.sha256', hashlib.sha256(original.encode()).hexdigest()+'\n')
        self.executable('init', 'printf "%s\\n" "$1" >> "$TRACE"\n')
        standins = """
ip() {
    case "$*" in
        '-4 route add '*)
            test "$(cat "$FIREWALL")" = 'fixture legacy firewall' || return 8
            printf 'legacy firewall observed\\n' >> "$TRACE"
            return 7;;
        *) return 0;;
    esac
}
"""
        result = self.run_operator((ROOT/'rollback-to-runtime.sh').read_text(), standins,
                                   CAMPUS_EGRESS_LIB_DIR=str(ROOT), CAMPUS_EGRESS_CONFIG_DIR=str(self.path),
                                   FIREWALL=str(self.path/'firewall.user'))
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual((self.path/'firewall.user').read_text(), original)
        self.assertFalse((self.path/'disabled').exists())
        self.assertIn('legacy firewall observed', (self.path/'trace').read_text())
        self.assertTrue((self.path/'trace').read_text().endswith('enable\nstart\n'))
        self.assertFalse(list(self.path.glob('firewall.user.a4-restore.*')))

    def test_failed_catalog_apply_restores_previous_catalog(self):
        data = json.loads((ROOT/'examples/targets.example.json').read_text())
        previous = {**data,'sites':[]}
        catalog = self.private('targets.json',json.dumps(previous))
        runtime = self.path/'runtime'
        runtime.write_text(
            '#!/bin/sh\n'
            'if [ "$1" != apply ]; then exit 3; fi\n'
            'if [ ! -f "$CALLED" ]; then touch "$CALLED"; exit 7; fi\n'
            'cmp "$CATALOG" "$PREVIOUS"\n'
        )
        runtime.chmod(0o700)
        copy = self.private('old.json',json.dumps(previous))
        script = control.apply_command(data)
        script = script.replace('/etc/a4-campus-egress',str(self.path))
        script = script.replace('/var/lock/a4-campus-control.lock',str(self.path/'control.lock'))
        script = script.replace('/usr/sbin/a4-campus-egress',str(runtime))
        script = script.replace('/etc/dnsmasq.d/a4-campus-upstream.conf',str(self.path/'upstream.conf'))
        script = script.replace('/var/etc/dnsmasq.conf',str(self.path/'dnsmasq.conf'))
        result = subprocess.run(
            ['/bin/sh','-c',MOCK + '\n' + script],
            env={**os.environ,'CALLED':str(self.path/'called'),'CATALOG':str(catalog),'PREVIOUS':str(copy)},
            capture_output=True,text=True,timeout=5
        )
        self.assertEqual(result.returncode,1,result.stderr)
        self.assertTrue((self.path/'called').exists())
        self.assertEqual(json.loads(catalog.read_text()),previous)


if __name__ == '__main__':
    unittest.main()
