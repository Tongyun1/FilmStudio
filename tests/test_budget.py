import sys
import unittest
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
for rel in ("server/model_center/filmstudio","model_center/filmstudio"):
    p=ROOT/rel
    if p.is_dir() and str(p) not in sys.path:sys.path.insert(0,str(p))
from budget import h3_plan
import occupancy
from unittest.mock import patch,Mock
from types import SimpleNamespace


class BudgetTests(unittest.TestCase):
    def test_balanced(self):
        for count in range(1,9):
            plans=h3_plan([21000]*count,17078)
            h=[p["heads"] for p in plans]
            self.assertEqual(sum(h),56)
            self.assertLessEqual(max(h)-min(h),1)
            self.assertGreater(min(h),0)
            self.assertTrue(all(0<=p["layers"]<=50 and p["limit"]==19464 for p in plans))

    def test_skew(self):
        plan=h3_plan([11000,21000,21000,21000],17078)
        self.assertLess(plan[0]["heads"],plan[1]["heads"])
        self.assertEqual(sum(p["heads"] for p in plan),56)

    def test_stream_fallback_and_too_large(self):
        self.assertLess(h3_plan([21000],17078)[0]["layers"],50)
        self.assertTrue(all(p["expanded"] for p in h3_plan([21000]*4,17078)))
        self.assertTrue(all(not p["expanded"] and p["layers"]<=24 for p in h3_plan([21000]*4,17078,True)))
        with self.assertRaises(MemoryError):h3_plan([21000,3000],17078)
        with self.assertRaises(MemoryError):h3_plan([21000]*4,200000)


class OccupancyTests(unittest.TestCase):
    @patch.object(occupancy,"query")
    def test_scope(self,query):
        query.return_value=[("GPU-A","120"),("GPU-B","812"),("GPU-C","222")]
        self.assertEqual(occupancy.conflicts({"GPU-A":"3","GPU-B":"4"},{"120"}),["4"])

    @patch.object(occupancy.time,"sleep")
    @patch.object(occupancy,"conflicts",side_effect=[["0"],["0"],[]])
    def test_resume_after_other_process(self,query,sleep):
        release=Mock()
        check=Mock()
        self.assertTrue(occupancy.yield_cards({},[(None,SimpleNamespace(pid=1234))],release,check))
        release.assert_called_once()
        self.assertEqual(check.call_count,2)
        self.assertIn("1234",query.call_args_list[0].args[1])
        self.assertNotIn("1234",query.call_args_list[1].args[1])

    @patch.object(occupancy,"conflicts",return_value=["2"])
    def test_give_up(self,query):
        release=Mock()
        with self.assertRaisesRegex(ValueError,"GPU 2"):
            occupancy.yield_cards({},[],release,Mock(),timeout=0)
        release.assert_called_once()
