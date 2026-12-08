#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('priority_controller', Path(__file__).with_name('priority-controller.py'))
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)


def m(au, at, du, dt):
    return {'api': {'utilization': au, 'throttled_fraction': at},
            'db': {'utilization': du, 'throttled_fraction': dt}}


class ControllerTests(unittest.TestCase):
    def test_dual_saturation(self):
        x = m(.9,.2,.99,.95)
        self.assertEqual(c.direction(x,80,'legacy'),0)
        self.assertEqual(c.direction(x,80,'db-priority'),-1)
        self.assertEqual(c.direction(x,70,'db-priority'),-1)
        self.assertEqual(c.direction(x,60,'db-priority'),0)
    def test_spare_donor_and_recovery(self):
        for policy in ('legacy','db-priority'):
            self.assertEqual(c.direction(m(.5,.1,.99,.95),60,policy),-1)
            self.assertEqual(c.direction(m(.95,.8,.2,.0),60,policy),1)
            self.assertEqual(c.direction(m(.95,.8,.2,.0),80,policy),0)
            self.assertEqual(c.direction(m(.5,.1,.99,.95),40,policy),0)
    def test_no_transfer_without_severe_db_pressure(self):
        self.assertEqual(c.direction(m(.9,.2,.85,.9),80,'db-priority'),0)
        self.assertEqual(c.direction(m(.9,.2,.99,.2),80,'db-priority'),0)
        self.assertEqual(c.direction(m(.5,.0,.3,.0),80,'db-priority'),0)
    def test_transfer_decrease_first(self):
        state={'api':80,'db':20}; history=[]
        def docker(*args):
            service=args[-1]; state[service]=round(float(args[-2])*100)
            history.append(dict(state)); self.assertLessEqual(sum(state.values()),100)
        def verify(ids, expected): self.assertEqual(state,expected)
        with patch.object(c,'docker',docker), patch.object(c,'verify',verify):
            self.assertEqual(c.transfer({'api':'api','db':'db'},dict(state),70,lambda *a,**k:None),{'api':70,'db':30})
            self.assertEqual(c.transfer({'api':'api','db':'db'},dict(state),80,lambda *a,**k:None),{'api':80,'db':20})
        self.assertEqual(history,[{'api':70,'db':20},{'api':70,'db':30},{'api':70,'db':20},{'api':80,'db':20}])
    def test_failed_decrease_never_increases(self):
        with patch.object(c,'verify'), patch.object(c,'docker',side_effect=RuntimeError('update failed')) as docker:
            with self.assertRaises(RuntimeError):
                c.transfer({'api':'api','db':'db'},{'api':80,'db':20},70,lambda *a,**k:None)
            self.assertEqual(docker.call_count,1)

if __name__ == '__main__': unittest.main()
