"""Offline deployment and operator-control regressions."""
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
