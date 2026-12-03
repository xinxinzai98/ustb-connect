"""Run router shell code with in-memory or temporary-file replacements for OpenWrt operations."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROUTER = Path(__file__).resolve().parents[1]
SHIMS = r"""
jsonfilter() { python3 "$FIXTURE/jsonfilter.py" "$@"; }
id() { printf '0\n'; }
ls() { command ls "$@" | awk '{$3=0; print}'; }
logger() { :; }
ip() {
    case "$*" in
        '-o -6 addr show dev example-wan scope global'|'-o -6 addr show dev example-wan scope global to 2001:db8:1234:1::/64')
            printf '1: example-wan inet6 2001:db8:1234:1::10/64 scope global\n';;
        '-o -4 addr show dev example-wan')
            printf '1: example-wan inet 192.0.2.10/24 scope global\n';;
        *) return 1;;
    esac
}
curl() {
    case "$*" in
        *--data-binary*) printf 'POST\n' >> "$FIXTURE/calls"; return 1;;
        *drcom/chkstatus*)
            printf 'status\n' >> "$FIXTURE/calls"
            printf 'dr1002({"result":%s,"uid":"fixture"});' "${FIXTURE_CAMPUS:-1}";;
        *) printf 'probe\n' >> "$FIXTURE/calls"; return 7;;
    esac
}
"""


class OfflineRouter(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(prefix="ustb-router-test-")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        stub = self.root / "jsonfilter.py"
        stub.write_text(
            """import json, sys
from pathlib import Path
args=sys.argv[1:]
data=json.loads(Path(args[1]).read_text() if args[0]=='-i' else sys.stdin.read())
value=data.get(args[-1].removeprefix('@.'))
if value is not None: print(json.dumps(value) if isinstance(value,bool) else value)
""",
            encoding="utf-8",
        )
        source = (ROUTER / "ustb-login").read_text(encoding="utf-8")
        source = source.replace("config=/etc/ustb-login.json", 'config="$FIXTURE/config.json"')
        source = source.replace(
            "deployment_file=/etc/ustb-login.deployment", 'deployment_file="$FIXTURE/deployment"'
        )
        source = source.replace("state=/tmp/owner-ustb-login", 'state="$FIXTURE/state"')
        self.source = source
        self.script = self.root / "runner"
        self.script.write_text(SHIMS + source, encoding="utf-8")
        self.config = self.root / "config.json"
        self.deployment = self.root / "deployment"

    def run_script(self, mode):
        return subprocess.run(
            ["/bin/sh", str(self.script), mode],
            env={**os.environ, "FIXTURE": str(self.root)},
            capture_output=True,
            text=True,
            timeout=8,
        )

    def write_scope(self, marker, **changes):
        payload = json.loads((ROUTER / "config.example.json").read_text(encoding="utf-8"))
        self.config.write_text(json.dumps({**payload, **changes}), encoding="utf-8")
        self.deployment.write_text(marker + "\n", encoding="utf-8")
        self.config.chmod(0o600)
        self.deployment.chmod(0o600)

    def test_original_selftest_with_openwrt_jsonfilter_stub(self):
        result = self.run_script("selftest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("own IPv6 normalization", result.stdout)
        self.assertFalse((self.root / "calls").exists())

    def test_missing_mismatched_or_unprotected_scope_never_probes(self):
        self.assertEqual(self.run_script("status").returncode, 2)
        self.write_scope("wrong-deployment")
        self.assertEqual(self.run_script("status").returncode, 2)
        self.write_scope("example-router", ipv6Prefix="2001:db8:1234:1::/48")
        self.assertEqual(self.run_script("status").returncode, 2)
        self.write_scope("example-router")
        self.config.chmod(0o644)
        self.assertEqual(self.run_script("status").returncode, 2)
        self.assertFalse((self.root / "calls").exists())

    def test_status_checks_scoped_network_without_posting(self):
        self.write_scope("example-router", enabled=True)
        result = self.run_script("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("IPv4=Unavailable IPv6=Unavailable Campus=1", result.stdout)
        calls = (self.root / "calls").read_text(encoding="utf-8").splitlines()
        self.assertEqual(calls, ["status", "probe", "probe", "probe", "probe"])

    def test_run_requires_three_failures_and_preserves_cooldown(self):
        self.write_scope("example-router", enabled=True)
        functions, marker, _ = self.source.partition("\nmode=${1:-status}")
        self.assertTrue(marker)
        harness = r"""
mode=run
load_scope
failures=0
mkdir "$state"
now() { printf '450\n'; }
sleep() { :; }
cycle
cycle
if grep -q '^POST$' "$FIXTURE/calls"; then exit 3; fi
cycle
cycle
"""
        self.script.write_text(SHIMS + functions + harness, encoding="utf-8")
        result = subprocess.run(
            ["/bin/sh", str(self.script)],
            env={**os.environ, "FIXTURE": str(self.root), "FIXTURE_CAMPUS": "0"},
            capture_output=True,
            text=True,
            timeout=8,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines().count("POST"), 1)
        self.assertEqual((self.root / "state" / "last-post").read_text().strip(), "450")


if __name__ == "__main__":
    unittest.main()
