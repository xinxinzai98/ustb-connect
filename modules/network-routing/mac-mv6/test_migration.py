"""Offline checks for the installed paths and the desktop command contract."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import install
import keeper


class MigrationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.user = Path(temp.name)
        self.home = self.user / 'Library/Application Support/MacMV6Keeper'
        policy = json.loads(Path(__file__).with_name('policy.example.json').read_text())
        self.policy = {**policy, 'owner_uid': os.getuid()}

    def test_installer_uses_existing_label_and_preserves_live_tree(self):
        policy_path = self.user / 'policy.json'
        keeper.atomic_json(policy_path, self.policy)
        with patch.object(install, 'HOME', self.home), patch.object(Path, 'home', return_value=self.user), \
             patch.object(install, 'require_mac_user'), patch.object(Path, 'is_file', return_value=True), \
             patch.object(install.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as launch:
            install.install(policy_path)
            agent = self.user / 'Library/LaunchAgents/com.hive.mac-mv6-keeper.plist'
            spec = plistlib.loads(agent.read_bytes())
            self.assertEqual(spec['Label'], 'com.hive.mac-mv6-keeper')
            self.assertEqual(spec['ProgramArguments'], [
                '/opt/homebrew/bin/python3', '-I', str(self.home / 'keeper.py'), 'cycle'])
            self.assertEqual(spec['StartInterval'], 60)
            launch.assert_called_once()
            keeper.atomic_json(self.home / 'state.json', {'status':'Paused', 'last_attempt':9900})
            with self.assertRaisesRegex(RuntimeError, 'no overwrite'):
                install.install(policy_path)
            self.assertEqual(keeper.read_json(self.home / 'state.json')['last_attempt'], 9900)
            self.assertEqual(keeper.read_json(self.home / 'policy.json'), self.policy)
            launch.assert_called_once()

    def test_desktop_invocation_works_with_relocated_private_policy(self):
        import shutil
        self.home.mkdir(parents=True, mode=0o700)
        installed = self.home / 'keeper.py'
        shutil.copyfile(keeper.__file__, installed)
        installed.chmod(0o600)
        keeper.atomic_json(self.home / 'policy.json', {**self.policy, 'enabled': True})
        state = {'status':'Online', 'last_attempt':9900, 'associations':1}
        keeper.atomic_json(self.home / 'state.json', state)
        # The bridge uses -I, the installed path, --home and a single operation.
        for action, label, enabled in [('pause', 'Paused', False), ('resume', 'Resumed', True)]:
            result = subprocess.run([sys.executable, '-I', str(installed), '--home', str(self.home), action],
                                    capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), {'status':label})
            self.assertIs(keeper.read_json(self.home / 'policy.json')['enabled'], enabled)
            self.assertEqual(keeper.read_json(self.home / 'state.json'), state)

    def test_missing_policy_or_link_is_rejected_before_transport(self):
        with patch.object(keeper, 'Transport') as transport:
            with self.assertRaisesRegex(ValueError, '缺少运行目录'):
                keeper.execute(self.home, 'cycle')
            self.home.mkdir(parents=True, mode=0o700)
            with self.assertRaisesRegex(ValueError, '缺少私有 policy.json'):
                keeper.execute(self.home, 'cycle')
            outside = self.user / 'outside.json'
            keeper.atomic_json(outside, self.policy)
            (self.home / 'policy.json').symlink_to(outside)
            with self.assertRaisesRegex(ValueError, 'Private user-owned'):
                keeper.execute(self.home, 'cycle')
            transport.assert_not_called()

    def test_isolated_installer_imports_only_its_sibling(self):
        result = subprocess.run([sys.executable, '-IB', install.__file__, '--help'],
                                capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('--policy', result.stdout)


if __name__ == '__main__':
    unittest.main()
