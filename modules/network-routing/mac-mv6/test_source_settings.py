import copy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import keeper
import source_settings as module

FIXED = '2001:db8:1234:1::20'


class SettingsTests(unittest.TestCase):
    def test_interactive_helper_starts_in_the_same_isolated_mode_used_by_the_gui(self):
        result=subprocess.run([sys.executable,'-I',module.__file__,'--help'],capture_output=True,text=True,timeout=5)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('--address',result.stdout)

    def options(self, manual=False):
        return {'service': 'Wi-Fi', 'location': 'Automatic', 'interface': 'en0',
                'candidates': [FIXED], 'defaultIpv6': FIXED if manual else '2001:db8:1234:1::1234',
                'prefixLength': 64, 'gateway': 'fe80::1',
                'systemIpv6': {'mode': 'Manual' if manual else 'Automatic', 'address': FIXED if manual else 'none', 'router': 'fe80::1' if manual else 'none'}}

    def run_change(self, mode='fixed', error=None):
        temp = tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup);home = Path(temp.name)
        keeper.atomic_json(home/'policy.json', {'owner_uid':keeper.os.getuid(), 'enabled':True, 'interface':'en0'})
        keeper.atomic_json(home/'state.json', {'associations':1, 'last_attempt':9000})
        writes=[]
        with patch.object(module, 'network_options', side_effect=[self.options(),self.options(),self.options(True)]), \
             patch.object(module, 'Transport') as transport, \
             patch.object(module.subprocess, 'run') as run, \
             patch.object(module, 'apply_network') as apply, \
             patch.object(module, 'set_address_policy') as set_policy:
            transport.return_value.context.return_value={'local4':'192.0.2.103'}
            if error:
                set_policy.side_effect=error
            if error:
                with self.assertRaises(type(error)):
                    module.configure(home, mode, FIXED)
            else:
                module.configure(home, mode, FIXED)
            return home,apply.call_args_list,set_policy.call_args_list,run.call_args_list

    def test_fixed_apply_requires_native_verification_and_never_changes_auth_budget(self):
        home,calls,policy_calls,admin_calls=self.run_change()
        self.assertEqual(calls[0].args,('Wi-Fi','fixed',FIXED,64,'fe80::1'))
        self.assertEqual(policy_calls[0].args,(home,'fixed',FIXED))
        self.assertEqual(admin_calls[0].args[0],['/usr/bin/sudo','-v'])
        self.assertEqual(keeper.read_json(home/'state.json'),{'associations':1,'last_attempt':9000})
        self.assertEqual(keeper.read_json(home/'address-settings.json')['association_requests'],0)
        self.assertTrue(keeper.read_json(home/'original-ipv6.json')['active'])

    def test_policy_commit_failure_restores_automatic_without_resetting_budget(self):
        home,calls,_,_=self.run_change(error=OSError('disk unavailable'))
        self.assertEqual(calls[-1].args,('Wi-Fi','auto'))
        result=keeper.read_json(home/'address-settings.json')
        self.assertTrue(result['rollback_confirmed']);self.assertFalse(result['policy_committed'])
        self.assertEqual(keeper.read_json(home/'state.json')['associations'],1)

    def test_foreign_or_temporary_address_cannot_reach_administrator_request(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp);keeper.atomic_json(home/'policy.json',{'owner_uid':keeper.os.getuid(),'interface':'en0'})
            with patch.object(module,'network_options',return_value=self.options()), patch.object(module.subprocess,'run') as run:
                with self.assertRaises(ValueError):module.configure(home,'fixed','2001:db8:1234:1::9999')
                run.assert_not_called()

    def test_restore_automatic_works_without_campus_route_and_only_for_owned_settings(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp);keeper.atomic_json(home/'policy.json',{'owner_uid':keeper.os.getuid(),'interface':'en0','address_mode':'fixed'})
            keeper.atomic_json(home/'original-ipv6.json',{'owner_uid':keeper.os.getuid(),'original_mode':'Automatic','service':'Wi-Fi','location':'Automatic','fixed_ipv6':FIXED,'prefix':64,'gateway':'fe80::1','active':True})
            with patch.object(module,'network_service',return_value='Wi-Fi'),patch.object(module,'location',return_value='Automatic'), \
                 patch.object(module,'ipv6_configuration',side_effect=[self.options(True)['systemIpv6'],self.options(True)['systemIpv6'],self.options()['systemIpv6']]), \
                 patch.object(module.subprocess,'run'),patch.object(module,'apply_network') as apply,patch.object(module,'set_address_policy') as policy:
                module.configure(home,'auto')
                apply.assert_called_once_with('Wi-Fi','auto');policy.assert_called_once_with(home,'auto',None)
            self.assertFalse(keeper.read_json(home/'original-ipv6.json')['active'])

    def test_native_command_surface_is_only_ipv6_settings(self):
        parse = module.ipaddress.IPv6Address
        # Only the native command builder treats the documentation address as global.
        def simulated_ipv6(value):
            return SimpleNamespace(is_global=True) if value == FIXED else parse(value)
        with patch.object(module.subprocess,'run') as run, \
             patch.object(module, 'ipaddress', SimpleNamespace(IPv6Address=simulated_ipv6)):
            module.apply_network('Wi-Fi','fixed',FIXED,64,'fe80::1')
            self.assertEqual(run.call_args.args[0],['/usr/bin/sudo','-n','/usr/sbin/networksetup','-setv6manual','Wi-Fi',FIXED,'64','fe80::1'])
            module.apply_network('Wi-Fi','auto')
            self.assertEqual(run.call_args.args[0],['/usr/bin/sudo','-n','/usr/sbin/networksetup','-setv6automatic','Wi-Fi'])

    def test_network_change_during_admin_confirmation_cancels_before_system_write(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp);keeper.atomic_json(home/'policy.json',{'owner_uid':keeper.os.getuid(),'interface':'en0'})
            changed=self.options();changed['gateway']='fe80::2'
            with patch.object(module,'network_options',side_effect=[self.options(),changed]),patch.object(module,'Transport'), \
                 patch.object(module.subprocess,'run'),patch.object(module,'apply_network') as apply:
                with self.assertRaises(RuntimeError):module.configure(home,'fixed',FIXED)
                apply.assert_not_called()
            self.assertFalse((home/'original-ipv6.json').exists())

    def test_uncertain_system_command_attempts_rollback_without_committing_policy(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp);keeper.atomic_json(home/'policy.json',{'owner_uid':keeper.os.getuid(),'interface':'en0'})
            with patch.object(module,'network_options',side_effect=[self.options(),self.options()]),patch.object(module,'Transport'), \
                 patch.object(module.subprocess,'run'),patch.object(module,'apply_network',side_effect=[subprocess.CalledProcessError(1,'networksetup'),None]) as apply, \
                 patch.object(module,'set_address_policy') as policy:
                with self.assertRaises(subprocess.CalledProcessError):module.configure(home,'fixed',FIXED)
                self.assertEqual(apply.call_args_list[-1].args,('Wi-Fi','auto'));policy.assert_not_called()
            self.assertTrue(keeper.read_json(home/'address-settings.json')['rollback_confirmed'])

    def test_existing_owned_manual_configuration_retains_original_receipt_on_rollback(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp);keeper.atomic_json(home/'policy.json',{'owner_uid':keeper.os.getuid(),'interface':'en0','address_mode':'fixed'})
            original={'owner_uid':keeper.os.getuid(),'original_mode':'Automatic','service':'Wi-Fi','location':'Automatic','fixed_ipv6':FIXED,'prefix':64,'gateway':'fe80::1','active':True}
            keeper.atomic_json(home/'original-ipv6.json',original)
            with patch.object(module,'network_options',return_value=self.options(True)),patch.object(module,'Transport'), \
                 patch.object(module.subprocess,'run'),patch.object(module,'apply_network') as apply,patch.object(module,'set_address_policy',side_effect=OSError('commit unavailable')):
                with self.assertRaises(OSError):module.configure(home,'fixed',FIXED)
                self.assertEqual(apply.call_args_list[-1].args,('Wi-Fi','fixed',FIXED,64,'fe80::1'))
            self.assertEqual(keeper.read_json(home/'original-ipv6.json'),original)


if __name__=='__main__':unittest.main()
