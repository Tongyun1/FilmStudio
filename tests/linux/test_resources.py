import sys
import unittest
from pathlib import Path
from unittest.mock import patch
from types import SimpleNamespace
ROOT=Path(__file__).resolve().parents[2]
for rel in ("server/scripts","scripts"):
    p=ROOT/rel
    if p.is_dir() and str(p) not in sys.path:sys.path.insert(0,str(p))
from studio_panel import availability, get_gpus, snapshot


class ResourceTests(unittest.TestCase):
    def test_busy_and_boundary(self):
        for used in (6,499,500,1024,4096):
            self.assertTrue(availability(used,24576,0,False)[0])
        for used,util,compute in [(4097,0,False),(499,1,False),(12,0,True),(12,0,None)]:
            self.assertFalse(availability(used,24576,util,compute)[0])

    @patch("studio_panel.run_cmd")
    def test_zero_util_is_not_ownership(self,run):
        run.side_effect=[SimpleNamespace(stdout="0, RTX, 500, 24576, 0, 30, GPU-abc\n1, RTX, 768, 24576, 0, 30, GPU-def",returncode=0),
                         SimpleNamespace(stdout="GPU-abc\n",returncode=0)]
        cards=get_gpus()
        self.assertFalse(cards[0]["idle"])
        self.assertTrue(cards[1]["idle"])

    @patch("studio_panel.get_gpus",return_value=[dict(index=1,idle=True)])
    @patch("studio_panel.instance",return_value=dict(live=True,gpus=[1]))
    def test_reserved(self,*mocks):
        self.assertFalse(snapshot()["gpus"][0]["idle"])

class HardwareTests(unittest.TestCase):
    def test_profile(self):
        from hardware import assess
        def gpu(i,gb,cap=8.6):
            return dict(index=i,used_mb=128,total_mb=gb*1024,capability=cap)
        for gb in [8,12,16,24,48]:
            self.assertTrue(availability(128,gb*1024,0,False)[0])
            self.assertEqual(assess([gpu(9,gb)],"wan-fast")["low"],gb<=16)
        self.assertTrue(assess([gpu(9,24,7.5)],"h3-i2v")["native"])
        self.assertFalse(assess([gpu(4,24),gpu(5,24)],"wan-fast")["native"])
        self.assertTrue(assess([gpu(4,24),gpu(5,12)],"wan-fast")["native"])
        with self.assertRaisesRegex(ValueError,"GPU 5"):
            assess([gpu(4,48),gpu(5,4)],"h3-r2v")
        with self.assertRaisesRegex(ValueError,"主模型"):
            assess([gpu(4,8)],"h3-t2v")
