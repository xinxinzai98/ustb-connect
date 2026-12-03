"""Offline contracts for the exact router shell; no network or device access."""
import ipaddress
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import parse_qs,urlsplit

SCRIPT = Path(__file__).with_name('owner-campus6-link')
FUNCTIONS = SCRIPT.read_text().rsplit('\ncase "${1:-status}"', 1)[0]
NAS = '2001:db8:1234:1::10'
OWN = '2001:db8:1234:1::1'


FIXTURE = '''
own=2001:db8:1234:1::1
campus_prefix=2001:db8:1234:1::/64
protected_mac=02:00:00:00:00:30
protected_ip=2001:db8:1234:1::30
protected_alias=2001:db8:1234:1::31
legacy_nas=2001:db8:1234:1::10
'''
# Source only the pure functions, before the production dependency and dispatch.
FUNCTIONS = FUNCTIONS.split('\nge_helper=', 1)[0]


def shell(code, args=(), ok=True):
    p = subprocess.run(['/bin/sh', '-c', FUNCTIONS+'\n'+FIXTURE+'\n'+code, 'contract', *args],
                       capture_output=True, text=True)
    assert (p.returncode == 0) == ok, (p.returncode, p.stdout, p.stderr)
    return p.stdout.strip()


def main():
    subprocess.run(['/bin/sh', '-n', str(SCRIPT)], check=True)
    checks = 0
    baseline = [10000, 2, 9940, 1000, 1, 0, 1, 1, 0]
    cases = [({}, 'Associate'), ({1: 0}, 'ConfirmingFailure'),
             ({1: 1}, 'ConfirmingFailure'), ({2: 0}, 'ConfirmingFailure'),
             ({2: 9000}, 'ConfirmingFailure'), ({2: 10001}, 'ConfirmingFailure'),
             ({3: 9999}, 'AssociationCooldown'), ({3: 11000}, 'AssociationCooldown'),
             ({4: 0}, 'AuthenticationDisabled'), ({5: 1}, 'ManualReviewRequired'),
             ({6: 0}, 'OriginalBindingProtected'), ({7: 0}, 'OriginalEgressUnavailable'),
             ({8: 1}, 'Online')]
    for updates, expected in cases:
        values = baseline.copy()
        for i, value in updates.items():
            values[i] = value
        assert shell('decision "$@"', map(str, values)) == expected
        checks += 1
    shell('decision "$@"', ['x', *map(str, baseline[1:])], ok=False)
    checks += 1
    for frame in ['dr1002({"result":1})', '     dr1002({"result":1})   ', '\tdr1002({"result":1});\r\n']:
        assert shell('printf "%s" "$1" | status_json', [frame]) == '{"result":1}'
        checks += 1
    assert shell('printf "%s" "$1" | status_json', ['other({"result":1})']) == ''
    checks += 1

    # Canonicalization is performed by the router's kernel in production.
    canon = ('canon6() { '+shlex.quote(sys.executable)+' -c '+
             shlex.quote('import ipaddress,sys; print(ipaddress.IPv6Address(sys.argv[1]))')+' "$1"; }\n')
    with tempfile.TemporaryDirectory(prefix='central6-public-') as folder:
        capture = Path(folder)/'curl-arguments'
        stub = canon + r'''
first=18000; last=18031
curl_base() { printf '%s\n' "$@" > "$CAPTURE"; printf '%s' "$RESPONSE"; }
'''
        for mode, expected in [('original', OWN), ('target', NAS)]:
            shell(stub+'CAPTURE=$1; RESPONSE=$2; public "$2" "$3"', [str(capture), expected, mode])
            args=capture.read_text().splitlines()
            assert args[args.index('--resolve')+1]=='api6.ipify.org:443:[2607:f2d8:1:3c::4]'
            assert args[-1]=='https://api6.ipify.org/'
            assert ('--local-port' in args)==(mode=='target')
            assert '-k' not in args and '--insecure' not in args
            checks+=1
        shell(stub+'CAPTURE=$1; RESPONSE=$2; public "$3" target', [str(capture), OWN, NAS], ok=False)
        shell(canon+'curl_base() { return 28; }; public "$1" original', [OWN], ok=False)
        checks+=2
    good = 'http://202.204.48.82/1.htm?mv6='+ipaddress.IPv6Address(NAS).exploded+'&url=http%3A%2F%2Fexample.com'
    for address in [ipaddress.IPv6Address(NAS).exploded, f'{int(ipaddress.IPv6Address(NAS)):032x}', NAS.replace(':', '%3A')]:
        url = good.replace(ipaddress.IPv6Address(NAS).exploded, address)
        out = shell(canon+'checked_redirect "$1" "$2"; printf "%s\\n" "$RESTORE_URL"', [url, NAS])
        restored=parse_qs(urlsplit(out).query)['mv6'][0]
        if ':' in address or '%3A' in address:
            assert restored==ipaddress.IPv6Address(OWN).exploded
        else:
            assert restored==f'{int(ipaddress.IPv6Address(OWN)):032x}'
        checks += 1
    for bad in [good.replace('202.204.48.82', 'example.com'), good+'&mv6='+OWN,
                good+'&unknown=1', good.replace('/1.htm?', '/other?'), good+'#frag',
                good.replace(ipaddress.IPv6Address(NAS).exploded, OWN),
                good.replace('http://', 'https://', 1), good+'&url=again']:
        shell(canon+'checked_redirect "$1" "$2"', [bad, NAS], ok=False)
        checks += 1
    for mac, addr in [('02:00:00:00:00:30', NAS),
                      ('02:00:00:00:00:10', '2001:db8:1234:1::30'),
                      ('02:00:00:00:00:10', OWN)]:
        shell('device NAS "$1" "$2" 0', [mac, addr], ok=False)
        checks += 1

    with tempfile.TemporaryDirectory(prefix='central6-contract-') as folder:
        ports=Path(folder)/'ports'
        for iface,value in [('eth0.1','0x1'),('ra0','0x2'),('rax0','0x3'),('oray_vnc','0x9'),('eth0.2','0xa')]:
            member=ports/iface;member.mkdir(parents=True);(member/'port_no').write_text(value+'\n')
        assert set(shell('physical_ports "$1"',[str(ports)]).splitlines())=={'1 eth0.1','2 ra0','3 rax0'}
        checks+=1
        common = canon+r'''
conf=$1; state=$1; global=$1/global.json; file=$1/NAS.json
printf '1\n' > "$conf/enabled"
printf 'NAS owned config\n' > "$conf/devices"
name=NAS; mac=02:00:00:00:00:10; addr=2001:db8:1234:1::10
first=18000; last=18063; now=10000; associations=1; restores=0; blocked=0
last_attempt=1000; failures=3; last_failure=9940
known_neighbor() { return 0; }
capture_existing() { return 0; }
protected_healthy() { return 0; }
sample_session() { bound6=$own; }
public() { [ "$2" = original ] || [ -f "$conf/sent" ]; }
curl_base() {
  case " $* " in
    *' -D '*) printf 'HTTP/1.1 302 Found\r\nLocation: http://202.204.48.82/1.htm?mv6=2001:db8:1234:1::10&url=test\r\n\r\n';;
    *) test "$(cat "$global")" = '{"last_attempt":10000,"associations":2,"restores":0,"blocked":1}'
       printf 'sent\n' >> "$conf/sent";;
  esac
}
'''
        out = shell(common+'associate; cat "$global"; printf "%s\\n" "$status"', [folder])
        assert '"blocked":0' in out and out.endswith('Associated')
        assert (Path(folder)/'sent').read_text().count('sent') == 1
        checks += 1
        (Path(folder)/'sent').unlink()
        shell(common+'save_global() { return 1; }; associate', [folder], ok=False)
        assert not (Path(folder)/'sent').exists()
        checks += 1
        shell(common+'sample_session() { bound6=2001:db8:1234:1::30; }; associate', [folder], ok=False)
        assert not (Path(folder)/'sent').exists()
        checks += 1
        shell(common+'known_neighbor() { return 1; }; associate', [folder], ok=False)
        assert not (Path(folder)/'sent').exists()
        checks += 1
        shell(common+'public() { return 0; }; associate', [folder])
        assert not (Path(folder)/'sent').exists()
        checks += 1
        # Uncertain completion stops; restoring is restricted to our two sources.
        transport = r'''
curl_base() {
  case " $* " in
    *' -D '*) printf 'HTTP/1.1 302 Found\r\nLocation: http://202.204.48.82/1.htm?mv6=2001:db8:1234:1::10&url=test\r\n\r\n';;
    *) grep -q '"blocked":1' "$global"; printf 'sent\n' >> "$conf/sent";;
  esac
}
'''
        scenarios = [
            ('public() { [ "$2" = original ]; }', 1, 0),
            ('public() { [ "$2" = original ]; }; sample_session() { if [ -f "$conf/sent" ]; then bound6=2001:db8:1234:1::30; else bound6=$own; fi; }', 1, 0),
            ('public() { [ "$2" = original ] && [ ! -f "$conf/sent" ]; }; sample_session() { if [ -f "$conf/sent" ]; then bound6=$addr; else bound6=$own; fi; }', 3, 2),
        ]
        for override, requests, expected_restores in scenarios:
            shell(common+transport+override+'\nassociate; test "$status" = ManualReviewRequired', [folder])
            state = json.loads((Path(folder)/'global.json').read_text())
            assert state['blocked'] == 1 and state['restores'] == expected_restores
            assert (Path(folder)/'sent').read_text().count('sent') == requests
            (Path(folder)/'sent').unlink()
            checks += 1

        # Adding an address cannot silently displace an already working one.
        baseline_protection=r'''
capture_existing() { printf 'Existing 02:00:00:00:00:99 2001:db8:1234:1::99 1\n'; }
protected_healthy() { test -f "$conf/baseline-restored"; }
first_failed_protected() { if [ ! -f "$conf/baseline-restored" ]; then cat "$guardfile"; fi; }
protected_restore_url() { printf 'http://202.204.48.82/1.htm?mv6=2001:db8:1234:1::99'; }
curl_base() {
  case " $* " in
    *' -D '*) printf 'HTTP/1.1 302 Found\r\nLocation: http://202.204.48.82/1.htm?mv6=2001:db8:1234:1::10&url=test\r\n\r\n';;
    *'mv6=2001:db8:1234:1::99'*) touch "$conf/baseline-restored";printf 'sent\n' >> "$conf/sent";;
    *) printf 'sent\n' >> "$conf/sent";;
  esac
}
'''
        shell(common+baseline_protection+'\nassociate; test "$status" = ManualReviewRequired', [folder])
        state=json.loads((Path(folder)/'global.json').read_text())
        assert state['blocked']==1 and state['restores']==1
        assert (Path(folder)/'sent').read_text().count('sent')==2
        assert (Path(folder)/'baseline-restored').exists()
        (Path(folder)/'sent').unlink();(Path(folder)/'baseline-restored').unlink()
        checks+=1
        # The portal can report the attempted target while the original router
        # still passes: recovery must address the lost previous source.
        changed_binding='sample_session() { if [ -f "$conf/sent" ]; then bound6=$addr; else bound6=$own; fi; }'
        shell(common+baseline_protection+changed_binding+'\nassociate; test "$status" = ManualReviewRequired',[folder])
        assert (Path(folder)/'baseline-restored').exists()
        assert json.loads((Path(folder)/'global.json').read_text())['restores']==1
        (Path(folder)/'sent').unlink();(Path(folder)/'baseline-restored').unlink()
        checks+=1

        # Source exemption is granted only after a real successful target probe.
        cycle_stub=r'''
conf=$1; state=$1; printf 'T 02:00:00:00:00:99 2001:db8:1234:1::99 1\n' > "$conf/devices"
printf '1\n' > "$conf/enabled"
identity() { return 0; }; discovery_enabled() { return 1; }
device() { name=$1; mac=$2; addr=$3; slot=$4; }
prepare_probes() { return 0; }; probe_rules() { return 0; };prune_retired_native() { return 0; }
known_neighbor() { return 0; };sample_session() { bound6=$own; }
load_state() { failures=0;last_failure=0;last_attempt=0;blocked=0; }
date() { printf 10000; };save_device() { printf '%s\n' "$status"; }
native_apply() { printf 'NATIVE_APPLIED\n'; };native_remove() { printf 'SHARED_FALLBACK\n'; }
public() { [ "$2" = original ]; }
'''
        out=shell(cycle_stub+'cycle run',[folder])
        assert 'SHARED_FALLBACK' in out and 'NATIVE_APPLIED' not in out
        checks+=1
        out=shell(cycle_stub+'public() { return 0; }; cycle run',[folder])
        assert 'NATIVE_APPLIED' in out and 'SHARED_FALLBACK' not in out
        checks+=1

    print(json.dumps({'checks_passed': checks, 'network_access': False,
                      'covers': 'failure threshold, cooldown/clock, protected binding, redirects, protected exclusion, durable reservation before send'}, indent=2))


class OfflineContract(unittest.TestCase):
    def test_existing_contract_matrix(self):
        main()


if __name__ == '__main__':
    unittest.main()
