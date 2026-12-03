"""Replay synthetic LAN tables and address changes through the shipped awk."""
from pathlib import Path
import json
import subprocess
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
AWK=Path(__file__).with_name('owner-campus6-discovery.awk')
NAS='2001:db8:1234:1::10'
PC='2001:db8:1234:1::20'
NEW='2001:db8:1234:1::21'
MAC='02:00:00:00:00:20'
OWN='2001:db8:1234:1::1'


def main():
    inputs={
        'ports':'1 eth0.1\n2 ra0\n3 rax0\n',
        'fdb':f'1 02:00:00:00:00:10 no 1.0\n2 {MAC} no 1.0\n',
        'leases':'',
        'neighbors': f'{NAS} lladdr 02:00:00:00:00:10 REACHABLE\n'
                     f'fe80::10 lladdr 02:00:00:00:00:10 REACHABLE\n'
                     f'{PC} lladdr {MAC} STALE\nfe80::20 lladdr {MAC} REACHABLE\n'
                     f'{OWN} lladdr 02:00:00:00:00:01 REACHABLE\n'
                     '2001:db8:1234:1::30 lladdr 02:00:00:00:00:30 REACHABLE\n',
        'routes':f'{NAS} proto static\n{PC} proto static\n','registry':'',
        'seed':'NAS 02:00:00:00:00:10 '+NAS+' 0\n',
        'excluded':'02:00:00:00:00:30\n','confirmed':''}
    checks=0
    with tempfile.TemporaryDirectory(prefix='central6-discovery-') as folder:
        path=Path(folder)
        def run(now,mode='reconcile',overrides=None,ok=True,scope='2001:db8:1234:1::'):
            data={**inputs,**(overrides or {})}
            for name,text in data.items():(path/name).write_text(text)
            cmd=['awk','-v','mode='+mode,'-v','now='+str(now),'-v','own='+OWN,'-v','scope='+scope,'-v','denied_mac=02:00:00:00:00:30','-v','denied_ip=2001:db8:1234:1::30','-v','denied_alias=2001:db8:1234:1::31','-v','denied_name=protected']
            for field,name in [('registry_out','next-registry'),('devices_out','next-devices'),('active_out','next-active'),('exclusions_out','next-excluded')]:
                cmd+=['-v',field+'='+str(path/name)]
            cmd+=['-f',str(AWK)]+[str(path/x) for x in inputs]
            result=subprocess.run(cmd,capture_output=True,text=True)
            assert (result.returncode==0)==ok,(result.stdout,result.stderr)
            if not ok:return None
            if mode=='candidates':return set(result.stdout.splitlines())
            return {'report':json.loads(result.stdout),**{x:(path/('next-'+x)).read_text() for x in ['registry','devices','active','excluded']}}
        candidates=run(10000,'candidates')
        assert candidates=={'02:00:00:00:00:10 '+NAS,MAC+' '+PC}
        checks+=1
        compact = run(10000, 'candidates', {
            key: value.replace('2001:db8:1234:1::', '2001:db8::') for key, value in inputs.items()
        }, scope='2001:db8::')
        assert compact == {candidate.replace('2001:db8:1234:1::', '2001:db8::') for candidate in candidates}
        checks+=1
        confirmed=inputs['neighbors'].replace(' STALE',' REACHABLE')
        first=run(10000,overrides={'neighbors':confirmed})
        assert first['report']['pending_addresses']==1 and first['devices'].splitlines()==[inputs['seed'].strip()]
        checks+=1
        assert first['excluded'].splitlines()==['02:00:00:00:00:30']
        checks+=1
        early=run(10010,overrides={'neighbors':confirmed,'registry':first['registry']})
        assert PC not in early['devices']
        checks+=1
        second=run(10060,overrides={'neighbors':confirmed,'registry':first['registry'],'excluded':first['excluded']})
        assert len(second['devices'].splitlines())==2 and PC in second['devices']
        assert '02:00:00:00:00:30' not in second['devices'] and second['report']['excluded_protected_addresses']==2
        checks+=2
        changed={'neighbors':confirmed.replace(PC,NEW),'routes':inputs['routes'].replace(PC,NEW)}
        third=run(10120,overrides={**changed,'registry':second['registry']})
        assert NEW not in third['devices'] and PC in third['devices']
        checks+=1
        fourth=run(10180,overrides={**changed,'registry':third['registry']})
        assert PC in fourth['devices'] and NEW in fourth['devices']
        assert PC not in fourth['active'] and NEW in fourth['active']
        checks+=2
        keep=run(11000,overrides={**changed,'registry':fourth['registry']})
        retired=run(11900,overrides={**changed,'registry':keep['registry']})
        assert PC not in retired['devices'] and NEW in retired['devices']
        checks+=1
        rotated_protected='2001:db8:1234:1::60'
        excluded=run(12000,overrides={'neighbors':confirmed+rotated_protected+' lladdr 02:00:00:00:00:30 REACHABLE\n','routes':inputs['routes']+'\n'+rotated_protected+' proto static metric 1024\n'})
        assert rotated_protected not in excluded['active'] and excluded['report']['excluded_protected_addresses']==3
        checks+=1
        newmac='02:00:00:00:00:60'
        alias_data={'neighbors':confirmed+rotated_protected+' lladdr '+newmac+' REACHABLE\nfe80::60 lladdr '+newmac+' REACHABLE\n',
                    'routes':inputs['routes']+'\n'+rotated_protected+' proto static metric 1024\n',
                    'fdb':inputs['fdb']+'2 '+newmac+' no 1.0\n',
                    'leases':inputs['leases']+'\n99999 '+newmac+' 192.0.2.104 protected-fixture id\n'}
        alias=run(12100,overrides=alias_data)
        assert newmac in alias['excluded'] and newmac not in alias['active']
        alias_data['leases']=inputs['leases'];alias_data['excluded']=alias['excluded']
        alias_again=run(12200,overrides=alias_data)
        assert newmac not in alias_again['active'] and NAS in alias_again['active'] and PC in alias_again['active']
        checks+=2
        noport=run(13000,'candidates',{'ports':'1 eth0.1\n2 oray_vnc\n'})
        assert MAC+' '+PC not in noport and '02:00:00:00:00:10 '+NAS in noport
        checks+=1
        conflict=run(13000,'candidates',{'neighbors':confirmed+PC+' lladdr 02:00:00:00:00:10 REACHABLE\n'})
        assert all(PC not in x for x in conflict)
        checks+=1
        stale=run(13100,overrides={'registry':second['registry']})
        assert PC not in stale['active']
        checks+=1
        recent=run(13100,overrides={'registry':second['registry'],'confirmed':MAC+' '+PC+'\n'})
        assert PC in recent['active']
        failed=run(13100,overrides={'neighbors':inputs['neighbors'].replace(PC+' lladdr '+MAC+' STALE',PC+' FAILED'),'confirmed':MAC+' '+PC+'\n'})
        assert PC not in failed['active']
        checks+=2
        invalid=second['registry']+second['registry'].splitlines()[0]+'\n'
        run(13200,overrides={'registry':invalid},ok=False);checks+=1
        # More discovered addresses than probe slots are explicitly deferred.
        extra_neigh=confirmed;extra_routes=inputs['routes']+'\n'
        for i in range(20):
            address='2001:db8:1234:1::'+format(100+i,'x')
            extra_neigh+=address+' lladdr '+MAC+' REACHABLE\n'
            extra_routes+=address+' proto static metric 1024\n'
        many=run(14000,overrides={'neighbors':extra_neigh,'routes':extra_routes})
        full=run(14060,overrides={'neighbors':extra_neigh,'routes':extra_routes,'registry':many['registry']})
        assert len(full['devices'].splitlines())==16 and full['report']['capacity_deferred']==6
        assert len({x.split()[3] for x in full['devices'].splitlines()})==16
        checks+=2
    print(json.dumps({'checks_passed':checks,'live_network_changes':0,'cases':'actual LAN filtering, two observations, IPv6 rotation and retirement, protected MAC and hostname, upstream exclusion, conflicts, capacity'},indent=2))


class OfflineContract(unittest.TestCase):
    def test_existing_contract_matrix(self):
        main()


if __name__ == '__main__':
    unittest.main()
