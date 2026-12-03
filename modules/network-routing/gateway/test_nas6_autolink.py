import copy
import unittest

import owner_nas6_link as module
from types import SimpleNamespace

FIXTURE=SimpleNamespace(NAS='2001:db8:1234:1::10', ORIGINAL='2001:db8:1234:1::1',
                        CAMPUS4='198.51.100.10', LAN4='192.0.2.10', UID_HASH='a'*64,
                        ECHO='2001:db8:1234:2::1')



def sample(native=False,original=True,bound=FIXTURE.ORIGINAL,uid=FIXTURE.UID_HASH):
    return {'NAS':native,'original':original,'campus':{'result':1,'v4ip':FIXTURE.CAMPUS4,'v6ip':bound,'uid_hash':uid}}


class Fake:
    def __init__(self,*samples):self.samples=list(samples);self.sent=[]
    def sample(self):
        value=self.samples.pop(0)
        if isinstance(value,Exception):raise value
        return value
    def redirect(self):return 'http://202.204.48.82/1.htm?mv6='+FIXTURE.NAS+'&url='
    def link(self,url):self.sent.append(url)


class Contract(unittest.TestCase):
    def controller(self,transport,enabled=True,state=None):
        saved=[]
        c=module.Controller(transport,state if state is not None else {'failures':2,'last_failure_at':9950},lambda value:saved.append(copy.deepcopy(value)),FIXTURE,enabled)
        return c,saved

    def test_healthy_does_not_associate(self):
        t=Fake(sample(True));c,_=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'Online');self.assertEqual(t.sent,[])

    def test_disabled_does_not_associate(self):
        t=Fake(sample());c,_=self.controller(t,False)
        self.assertEqual(c.step(10000)['status'],'AuthenticationDisabled');self.assertEqual(t.sent,[])

    def test_exactly_three_failures_required(self):
        t=Fake(sample(),sample(),sample(),sample(),sample(True));c,_=self.controller(t,state={})
        self.assertEqual(c.step(10000)['status'],'ConfirmingNASFailure')
        self.assertEqual(c.step(10060)['status'],'ConfirmingNASFailure');self.assertEqual(t.sent,[])
        self.assertEqual(c.step(10120)['status'],'NASAssociated');self.assertEqual(len(t.sent),1)

    def test_unknown_preflight_cannot_send(self):
        t=Fake(RuntimeError('status observation lost'));c,_=self.controller(t)
        with self.assertRaises(RuntimeError):c.step(10000)
        self.assertEqual(t.sent,[]);self.assertNotIn('last_attempt',c.state)
        self.assertEqual(c.state['failures'],0)

    def test_binding_change_breaks_failure_sequence(self):
        t=Fake(sample(uid='different'),sample(),sample(),sample(),sample(),sample(True));c,_=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'OriginalBindingProtected')
        self.assertEqual(c.step(10060)['status'],'ConfirmingNASFailure')
        self.assertEqual(c.step(10120)['status'],'ConfirmingNASFailure');self.assertEqual(t.sent,[])
        self.assertEqual(c.step(10180)['status'],'NASAssociated')

    def test_original_outage_breaks_failure_sequence(self):
        t=Fake(sample(original=False),sample());c,_=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'OriginalEgressUnavailable')
        self.assertEqual(c.step(10060)['status'],'ConfirmingNASFailure');self.assertEqual(c.state['failures'],1)
        self.assertEqual(t.sent,[])

    def test_stale_failures_do_not_trigger(self):
        t=Fake(sample());c,_=self.controller(t,state={'failures':2,'last_failure_at':9000})
        self.assertEqual(c.step(10000)['status'],'ConfirmingNASFailure');self.assertEqual(c.state['failures'],1)
        self.assertEqual(t.sent,[])

    def test_transport_probe_only_blocks_mutation_directly(self):
        t=module.Transport(FIXTURE,False)
        t.curl=lambda args:self.fail('A network mutation was attempted')
        with self.assertRaises(PermissionError):t.link('http://202.204.48.82/1.htm?mv6='+FIXTURE.NAS)

    def test_other_owner_and_protected_binding_are_protected(self):
        for value in [sample(uid='different'),sample(bound='2001:db8:1234:1::31')]:
            t=Fake(value);c,_=self.controller(t)
            self.assertEqual(c.step(10000)['status'],'OriginalBindingProtected');self.assertEqual(t.sent,[])

    def test_original_probe_failure_does_not_associate(self):
        t=Fake(sample(original=False));c,_=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'OriginalEgressUnavailable');self.assertEqual(t.sent,[])

    def test_fresh_session_change_is_protected(self):
        t=Fake(sample(),sample(uid='different'));c,_=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'CampusSessionChanged');self.assertEqual(t.sent,[])

    def test_spontaneous_recovery_does_not_associate(self):
        t=Fake(sample(),sample(True));c,_=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'Online');self.assertEqual(t.sent,[])

    def test_one_association_persisted_before_send(self):
        t=Fake(sample(),sample(),sample(True));c,saved=self.controller(t)
        self.assertEqual(c.step(10000)['status'],'NASAssociated')
        self.assertEqual(len(t.sent),1);self.assertTrue(saved[0]['blocked'])
        self.assertEqual(saved[0]['last_attempt'],10000);self.assertNotIn('blocked',c.state)

    def test_hourly_limit_survives_controller_restart(self):
        t=Fake(sample());c,_=self.controller(t,state={'failures':2,'last_failure_at':9950,'last_attempt':9900})
        self.assertEqual(c.step(10000)['status'],'AssociationCooldown');self.assertEqual(t.sent,[])

    def test_one_restore_then_manual_review(self):
        t=Fake(sample(),sample(),sample(original=False,bound=FIXTURE.NAS),sample(True))
        c,_=self.controller(t);result=c.step(10000)
        self.assertEqual(result['restores'],1);self.assertEqual(len(t.sent),2)
        self.assertEqual(module.checked_redirect(t.sent[0],FIXTURE)[1],t.sent[1])
        self.assertEqual(c.step(20000)['status'],'ManualReviewRequired');self.assertEqual(len(t.sent),2)

    def test_recovery_never_overwrites_protected(self):
        t=Fake(sample(),sample(),sample(original=False,bound='2001:db8:1234:1::31'))
        c,_=self.controller(t);self.assertEqual(c.step(10000)['restores'],0);self.assertEqual(len(t.sent),1)

    def test_restore_cap_is_two(self):
        bad=sample(original=False,bound=FIXTURE.NAS)
        t=Fake(sample(),sample(),bad,bad,bad);c,_=self.controller(t)
        self.assertEqual(c.step(10000)['restores'],2);self.assertEqual(len(t.sent),3)

    def test_unknown_outcome_stops_future_attempts(self):
        t=Fake(sample(),sample(),RuntimeError('observation lost'));c,saved=self.controller(t)
        with self.assertRaises(RuntimeError):c.step(10000)
        self.assertTrue(saved[-1]['blocked']);self.assertEqual(c.step(20000)['status'],'ManualReviewRequired')
        self.assertEqual(len(t.sent),1)

    def test_redirect_whitelist(self):
        for target in ['http://elsewhere.invalid/1.htm?mv6='+FIXTURE.NAS,
                       'http://202.204.48.82/1.htm?mv6='+FIXTURE.ORIGINAL,
                       'http://user@202.204.48.82/1.htm?mv6='+FIXTURE.NAS,
                       'http://202.204.48.82/1.htm?mv6='+FIXTURE.NAS+'&mv6='+FIXTURE.NAS,
                       'http://202.204.48.82/1.htm?mv6='+FIXTURE.NAS+'#fragment']:
            with self.assertRaises(ValueError):module.checked_redirect(target,FIXTURE)


if __name__=='__main__':unittest.main()
