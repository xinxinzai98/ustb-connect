import copy
import ipaddress
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import keeper

CURRENT = "2001:db8:1234:1::10"
STABLE = "2001:db8:1234:1::20"
OTHER = "2001:db8:1234:1::30"
NEW = "2001:db8:1234:1::40"


def enrollment(**changes):
    return {"owner_uid":keeper.os.getuid(), "enabled":True, "interface":"en0",
            "prefix":"2001:db8:1234:1::/64", "lan_prefix":"192.0.2.0/24",
            "gateway4":"192.0.2.1", "campus_ipv4":"198.51.100.10", "uid_hash":"a" * 64,
            **changes}


def sample(public=False, bound=STABLE, target=CURRENT, ipv4=True):
    return {"public": public, "bound": bound, "target": target, "ipv4": ipv4,
            "local4": "192.0.2.103", "owned": [STABLE, CURRENT, NEW]}


class Fake:
    def __init__(self, *samples):
        self.samples = list(samples)
        self.sent = []
        self.redirects = 0
        self.saved_before_send = None

    def sample(self):
        value = self.samples.pop(0)
        if isinstance(value, Exception):
            raise value
        return value

    def redirect(self, value):
        self.redirects += 1
        return "http://202.204.48.82/1.htm?mv6=" + value["target"] + "&url="

    def link(self, url, expected, source, bound_before):
        if self.saved_before_send:
            self.saved_before_send()
        self.sent.append((url, expected, source, bound_before))


class GuardTests(unittest.TestCase):
    def controller(self, transport, state=None, enabled=True):
        saved = []
        c = keeper.Controller(transport, state if state is not None else {},
                              lambda value: saved.append(copy.deepcopy(value)), enabled,
                              settle=lambda seconds: None)
        return c, saved

    def ready(self):
        return {"failures": 2, "failure_target": CURRENT, "last_failure_at": 9950}

    def test_healthy_source_does_not_touch_shared_binding(self):
        t = Fake(sample(True, bound=OTHER))
        c, _ = self.controller(t)
        self.assertEqual(c.step(10000)["status"], "OnlineSharedBinding")
        self.assertEqual(t.sent, [])

    def test_other_device_is_never_automatically_replaced(self):
        t = Fake(sample(bound=OTHER))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "OtherDeviceBound")
        self.assertEqual(t.redirects, 0)
        self.assertEqual(t.sent, [])

    def test_three_failures_and_persistence_precede_one_association(self):
        t = Fake(sample(), sample(), sample(), sample(), sample(True, bound=CURRENT))
        c, saved = self.controller(t)
        self.assertEqual(c.step(10000)["status"], "ConfirmingFailure")
        self.assertEqual(c.step(10060)["status"], "ConfirmingFailure")
        def persisted():
            self.assertTrue(saved[-1]["blocked"])
            self.assertEqual(saved[-1]["last_attempt"], 10120)
        t.saved_before_send = persisted
        self.assertEqual(c.step(10120)["status"], "Associated")
        self.assertEqual(len(t.sent), 1)
        self.assertEqual(c.state["last_successful_ipv6"], CURRENT)

    def test_rotated_source_starts_new_failure_sequence(self):
        t = Fake(sample(target=NEW))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "ConfirmingFailure")
        self.assertEqual(c.state["failures"], 1)
        self.assertEqual(t.sent, [])

    def test_old_failures_are_not_reused_after_sleep(self):
        t = Fake(sample())
        state = self.ready()
        state["last_failure_at"] = 9000
        c, _ = self.controller(t, state)
        self.assertEqual(c.step(10000)["status"], "ConfirmingFailure")
        self.assertEqual(c.state["failures"], 1)

    def test_prior_successful_address_is_owned_after_it_expires_locally(self):
        value = sample(bound=STABLE)
        value["owned"] = [CURRENT]
        t = Fake(value, value, sample(True, bound=CURRENT))
        state = {**self.ready(), "last_successful_ipv6": STABLE}
        c, _ = self.controller(t, state)
        self.assertEqual(c.step(10000)["status"], "Associated")

    def test_ipv4_outage_cannot_trigger_association(self):
        t = Fake(sample(ipv4=False))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "IPv4Unavailable")
        self.assertEqual(t.sent, [])

    def test_hourly_limit_survives_new_controller(self):
        t = Fake(sample())
        c, _ = self.controller(t, {**self.ready(), "last_attempt": 9900})
        self.assertEqual(c.step(10000)["status"], "AssociationCooldown")
        self.assertEqual(t.sent, [])

    def test_fresh_binding_change_cancels_request(self):
        t = Fake(sample(), sample(bound=OTHER))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "CampusSessionChanged")
        self.assertEqual(t.sent, [])

    def test_spontaneous_recovery_does_not_send(self):
        t = Fake(sample(), sample(True, bound=CURRENT))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "Online")
        self.assertEqual(t.sent, [])

    def test_unknown_result_blocks_future_attempts(self):
        t = Fake(sample(), sample(), RuntimeError("probe lost"), sample(bound=OTHER))
        c, saved = self.controller(t, self.ready())
        with self.assertRaises(RuntimeError):
            c.step(10000)
        self.assertTrue(saved[-1]["blocked"])
        self.assertEqual(c.step(20000)["status"], "ManualReviewRequired")
        self.assertEqual(len(t.sent), 1)

    def test_public_success_after_association_does_not_require_single_status_field(self):
        t = Fake(sample(), sample(), sample(True, bound=OTHER), sample(True, bound=OTHER))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "OnlineSharedBinding")
        self.assertFalse(c.state["blocked"])
        self.assertEqual(c.state["associations"], 1)
        self.assertEqual(c.step(10060)["status"], "OnlineSharedBinding")
        self.assertEqual(len(t.sent), 1)

    def test_readonly_success_can_resolve_uncertainty_without_resetting_budget(self):
        state = {"blocked": True, "last_attempt": 9900, "associations": 1}
        t = Fake(sample(True, bound=OTHER), sample(bound=OTHER))
        c, saved = self.controller(t, state)
        self.assertEqual(c.step(10000)["status"], "OnlineSharedBinding")
        self.assertFalse(c.state["blocked"])
        self.assertEqual(c.state["last_attempt"], 9900)
        self.assertEqual(c.state["associations"], 1)
        self.assertEqual(c.step(10060)["status"], "OtherDeviceBound")
        self.assertEqual(t.sent, [])
        self.assertEqual(saved, [])

    def test_failed_new_binding_gets_only_one_bounded_restore(self):
        t = Fake(sample(), sample(), sample(bound=CURRENT), sample(bound=OTHER))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "ManualReviewRequired")
        self.assertEqual(len(t.sent), 2)
        self.assertEqual(t.sent[1][1:], (STABLE, CURRENT, CURRENT))
        keeper.checked_redirect(t.sent[1][0], STABLE)
        self.assertEqual(c.step(20000)["status"], "ManualReviewRequired")
        self.assertEqual(len(t.sent), 2)

    def test_other_new_binding_is_not_overwritten_by_restore(self):
        t = Fake(sample(), sample(), sample(bound=OTHER))
        c, _ = self.controller(t, self.ready())
        self.assertEqual(c.step(10000)["status"], "ManualReviewRequired")
        self.assertEqual(len(t.sent), 1)

    def test_first_handoff_requires_exact_explicit_binding(self):
        for expected, wanted, count in ((OTHER, "Associated", 1), (STABLE, "OtherDeviceBound", 0)):
            t = Fake(sample(bound=OTHER), sample(bound=OTHER), sample(True, bound=CURRENT))
            c, _ = self.controller(t)
            self.assertEqual(c.step(10000, expected_bound=expected)["status"], wanted)
            self.assertEqual(len(t.sent), count)

    def test_paused_and_readonly_cannot_send(self):
        c, _ = self.controller(Fake(), enabled=False)
        self.assertEqual(c.step(10000)["status"], "Paused")
        t = Fake(sample())
        c, saved = self.controller(t, self.ready())
        self.assertEqual(c.step(10000, allow_send=False)["status"], "ProbeOnlyNeedsAssociation")
        self.assertEqual(t.sent, [])
        self.assertEqual(saved, [])

    def test_redirect_rejects_unpublished_or_ambiguous_destinations(self):
        good = "http://202.204.48.82/1.htm?mv6=" + CURRENT
        for url in (good.replace("202.204.48.82", "example.com"), good + "&mv6=" + CURRENT,
                    good + "#fragment", good.replace("http://", "http://user@"),
                    good + "&login=1", good.replace(CURRENT, OTHER)):
            with self.assertRaises(ValueError):
                keeper.checked_redirect(url, CURRENT)
        raw = format(int(ipaddress.IPv6Address(CURRENT)), "032x")
        url = "http://202.204.48.82/1.htm?mv6=" + raw + "&url="
        restored = keeper.retarget(url, CURRENT, STABLE)
        keeper.checked_redirect(restored, STABLE)
        self.assertIn(format(int(ipaddress.IPv6Address(STABLE)), "032x"), restored)

    def test_readonly_transport_fails_before_any_network_mutation(self):
        transport = keeper.Transport({}, False)
        with self.assertRaises(PermissionError):
            transport.link("unused", CURRENT, CURRENT, STABLE)

    def test_final_transport_guard_cancels_changed_source_or_binding(self):
        for target, bound in ((NEW, STABLE), (CURRENT, OTHER)):
            transport = keeper.Transport({"prefix": "2001:db8:1234:1::/64"}, True)
            with patch.object(transport, "context", return_value={"local4": "192.0.2.103", "target": target}), \
                 patch.object(transport, "campus", return_value=bound), \
                 patch.object(transport, "curl") as curl:
                with self.assertRaises(keeper.GuardPause):
                    transport.link("http://202.204.48.82/1.htm?mv6=" + CURRENT, CURRENT, CURRENT, STABLE)
                curl.assert_not_called()

    def test_echo_requires_valid_tls_exact_source_and_exact_public_address(self):
        transport = keeper.Transport({}, False)
        cases = [(0, OTHER, "200|0|" + CURRENT + "|" + keeper.ECHO6, False),
                 (60, CURRENT, "200|18|" + CURRENT + "|" + keeper.ECHO6, False),
                 (0, CURRENT, "200|0|" + OTHER + "|" + keeper.ECHO6, False),
                 (0, CURRENT, "200|0|" + CURRENT + "|::ffff:192.0.2.1", False),
                 (0, CURRENT, "200|0|" + CURRENT + "|" + keeper.ECHO6, True)]
        for code, body, metrics, expected in cases:
            response = keeper.subprocess.CompletedProcess([], code,
                stdout=(body + "\n__MV6_METRICS__" + metrics).encode(), stderr=b"")
            with patch.object(transport, "curl", return_value=response):
                self.assertEqual(transport.echo(CURRENT)[0], expected)

    def test_address_flags_do_not_promote_tentative_or_deprecated_sources(self):
        text = ("inet 192.0.2.103 netmask 0xffffff00\n"
                "inet6 " + STABLE + " prefixlen 64 autoconf secured\n"
                "inet6 " + CURRENT + " prefixlen 64 deprecated autoconf temporary\n"
                "inet6 " + NEW + " prefixlen 64 tentative\n")
        local, owned, preferred = keeper.parse_addresses(text, ipaddress.IPv6Network("2001:db8:1234:1::/64"))
        self.assertEqual(local, "192.0.2.103")
        self.assertEqual(owned, {STABLE, CURRENT})
        self.assertEqual(preferred, {STABLE})

    def test_probe_does_not_clear_persisted_protection_or_cooldown(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            policy = enrollment()
            state = {"blocked": True, "last_attempt": 9900, "associations": 1}
            keeper.atomic_json(home / "policy.json", policy)
            keeper.atomic_json(home / "state.json", state)
            with patch.object(keeper, "Transport", return_value=Fake(sample(bound=OTHER))):
                keeper.execute(home, "probe")
            self.assertEqual(keeper.read_json(home / "state.json"), state)

    def test_context_records_exact_guard_without_relaxing_network_checks(self):
        policy = {"interface": "en0", "prefix": "2001:db8:1234:1::/64",
                  "lan_prefix": "192.0.2.0/24", "gateway4": "192.0.2.1"}
        config = "inet 192.0.2.103 netmask 0xffffff00\ninet6 " + CURRENT + " prefixlen 64 autoconf temporary\n"
        route = "gateway: 192.0.2.1\ninterface: en0\n"
        cases = [(config.replace('192.0.2.103', '198.51.100.103'), route, CURRENT, 'IPv4AddressMismatch'),
                 (config, route.replace('192.0.2.1', '192.0.2.254'), CURRENT, 'GatewayMismatch'),
                 (config, route.replace('en0', 'utun7'), CURRENT, 'InterfaceMismatch'),
                 (config, route, NEW, 'IPv6SourceNotPreferred')]
        for ifconfig, routing, source, reason in cases:
            transport = keeper.Transport(policy, False)
            with patch.object(keeper.subprocess, 'check_output', side_effect=[ifconfig, routing]), \
                 patch.object(keeper.socket, 'socket') as socket:
                socket.return_value.__enter__.return_value.getsockname.return_value = (source, 1, 0, 0)
                with self.assertRaises(keeper.GuardPause) as caught:
                    transport.context()
                self.assertEqual(str(caught.exception), 'NetworkChanged')
                self.assertEqual(caught.exception.reason, reason)

    def test_fixed_mode_requires_local_non_temporary_and_actual_default_source(self):
        policy = {'interface': 'en0', 'prefix': '2001:db8:1234:1::/64',
                  'lan_prefix': '192.0.2.0/24', 'gateway4': '192.0.2.1',
                  'address_mode': 'fixed', 'fixed_ipv6': STABLE}
        config = 'inet 192.0.2.103 netmask 0xffffff00\ninet6 '+STABLE+' prefixlen 64 autoconf secured\ninet6 '+CURRENT+' prefixlen 64 autoconf temporary\n'
        route = 'gateway: 192.0.2.1\ninterface: en0\n'
        for selected, status in [(CURRENT, 'FixedSourcePending'), (STABLE, None)]:
            with patch.object(keeper.subprocess, 'check_output', side_effect=[config, route]), patch.object(keeper.socket, 'socket') as socket:
                socket.return_value.__enter__.return_value.getsockname.return_value = (selected, 1, 0, 0)
                if status:
                    with self.assertRaises(keeper.GuardPause) as caught:
                        keeper.Transport(policy, False).context()
                    self.assertEqual(str(caught.exception), status)
                else:
                    result = keeper.Transport(policy, False).context()
                    self.assertEqual(result['target'], STABLE)
                    self.assertEqual(result['stable_candidates'], [STABLE])
        policy['fixed_ipv6'] = CURRENT
        with patch.object(keeper.subprocess, 'check_output', side_effect=[config, route]), patch.object(keeper.socket, 'socket') as socket:
            socket.return_value.__enter__.return_value.getsockname.return_value = (CURRENT, 1, 0, 0)
            with self.assertRaises(keeper.GuardPause) as caught:
                keeper.Transport(policy, False).context()
            self.assertEqual(str(caught.exception), 'FixedAddressUnavailable')

    def test_guard_diagnostics_preserve_request_budget_and_healthy_result_clears_them(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            keeper.atomic_json(home / 'policy.json', enrollment())
            state = {'associations': 1, 'last_attempt': 9900, 'blocked': True,
                     'last_successful_ipv6': STABLE}
            keeper.atomic_json(home / 'state.json', state)
            fake = Fake(keeper.GuardPause('NetworkChanged', 'GatewayMismatch', {'observed_gateway': '192.0.2.254'}))
            ordinary = '2001:db8:abcd::7'
            observation = {'target': ordinary, 'bound': None, 'public': True, 'ipv4': None}
            with patch.object(keeper, 'Transport', return_value=fake), \
                 patch.object(fake, 'observe_wifi', create=True, return_value=(observation, None)) as probe:
                result = keeper.execute(home, 'cycle')
                probe.assert_called_once_with()
            self.assertEqual(result['status'], 'Online')
            self.assertTrue(result['wifi_only'])
            self.assertTrue(result['ipv6_public'])
            self.assertEqual(result['target_ipv6'], ordinary)
            self.assertIsNone(result['bound_ipv6'])
            self.assertEqual(result['guard_reason'], 'GatewayMismatch')
            for key, value in state.items():
                self.assertEqual(result[key], value)
            self.assertEqual(fake.sent, [])
            result['error_class'] = 'OldError'
            controller, _ = self.controller(Fake(sample(True)), result)
            healthy = controller.step(10000)
            for key in ('error_class', 'guard_reason', 'guard_context', 'wifi_only', 'wifi_ipv6_reason'):
                self.assertNotIn(key, healthy)

    def test_ordinary_wifi_only_probes_a_global_address_selected_on_wifi(self):
        transport = keeper.Transport({'interface': 'en0'})
        ordinary = '2001:db8:abcd::7'
        config = f'inet6 {ordinary} prefixlen 64 autoconf temporary\n'
        with patch.object(keeper.subprocess, 'check_output', return_value=config), \
             patch.object(keeper, 'outbound_ipv6', return_value=ordinary), \
             patch.object(transport, 'echo', return_value=(True, {'http': '200'})) as echo:
            result, reason = transport.observe_wifi()
            self.assertIsNone(reason)
            self.assertTrue(result['public'])
            echo.assert_called_once_with(ordinary)
        with patch.object(keeper.subprocess, 'check_output', return_value='inet6 fe80::1%en0 prefixlen 64'), \
             patch.object(transport, 'echo') as echo:
            result, reason = transport.observe_wifi()
            self.assertEqual(reason, 'NoGlobalIPv6')
            self.assertIsNone(result['target'])
            echo.assert_not_called()
        with patch.object(keeper.subprocess, 'check_output', return_value=config), \
             patch.object(keeper, 'outbound_ipv6', return_value=STABLE), \
             patch.object(transport, 'echo') as echo:
            result, reason = transport.observe_wifi()
            self.assertEqual(reason, 'NoWiFiSource')
            self.assertFalse(result['public'])
            echo.assert_not_called()

    def test_fixed_policy_needs_effective_source_and_preserves_pause_and_cooldown(self):
        with tempfile.TemporaryDirectory() as tmp:
            home=Path(tmp)
            original=enrollment(enabled=False)
            keeper.atomic_json(home/'policy.json',original)
            keeper.atomic_json(home/'state.json',{'associations':1,'last_attempt':9900})
            with patch.object(keeper,'Transport') as transport:
                transport.return_value.context.return_value={'target':CURRENT,'stable_candidates':[STABLE]}
                with self.assertRaises(ValueError):keeper.set_address_policy(home,'fixed',STABLE)
                self.assertEqual(keeper.read_json(home/'policy.json'),original)
                transport.return_value.context.return_value={'target':STABLE,'stable_candidates':[STABLE]}
                keeper.set_address_policy(home,'fixed',STABLE)
            policy=keeper.read_json(home/'policy.json');self.assertFalse(policy['enabled']);self.assertEqual(policy['fixed_ipv6'],STABLE)
            keeper.set_address_policy(home,'auto')
            policy=keeper.read_json(home/'policy.json');self.assertEqual(policy['address_mode'],'auto');self.assertNotIn('fixed_ipv6',policy)
            self.assertEqual(keeper.read_json(home/'state.json'),{'associations':1,'last_attempt':9900})


if __name__ == "__main__":
    unittest.main()
