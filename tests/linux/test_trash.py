"""Offline tests on an isolated export root. No production outputs needed."""
import hashlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[2]
for rel in ("server/scripts","scripts"):
    p=ROOT/rel
    if p.is_dir() and str(p) not in sys.path:sys.path.insert(0,str(p))

from exports import Exports


class TrashTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base=Path(tmp.name)
        self.free=True
        self.api=Exports(self.base/"output",lambda:{"8188":self.free})
        self.rel="8188/成片/a.mp4"
        self.file=self.api.root/self.rel
        self.file.parent.mkdir(parents=True)
        self.file.write_bytes(b"data")
        with patch("exports.time.monotonic",side_effect=[1,33]):
            self.api.scan()
            self.api.scan()
        self.stamp=str(self.file.stat().st_mtime_ns)
        self.sha=hashlib.sha256(b"data").hexdigest()

    def test_recycle(self):
        receipt=self.api.trash(self.rel,4,self.stamp,self.sha)
        self.assertFalse(self.file.exists())
        self.assertEqual(self.api.page(10,None)["items"],[])
        self.assertEqual((self.base/".filmstudio-trash"/receipt/"a.mp4").read_bytes(),b"data")

    def test_no_other_files(self):
        for rel in ["../a.mp4","8188/../a.mp4","8188/.a.mp4","8188/a.png","8189/a.mp4","a.mp4"]:
            with self.assertRaises((ValueError,OSError)):self.api.trash(rel,4,self.stamp,"")
        self.assertTrue(self.file.exists())

    def test_wrong_or_busy(self):
        for b,t,d in [(3,self.stamp,""),(4,"0",""),(4,self.stamp,"a"*64)]:
            with self.assertRaises(ValueError):self.api.trash(self.rel,b,t,d)
        self.free=False
        with self.assertRaises(ValueError):self.api.trash(self.rel,4,self.stamp,self.sha)
        self.assertTrue(self.file.exists())

    def test_replaced_or_linked(self):
        original=self.file.with_suffix(".bak")
        self.file.rename(original)
        self.file.write_bytes(b"data")
        with self.assertRaises(ValueError):self.api.trash(self.rel,4,self.stamp,self.sha)
        self.file.unlink()
        self.file.symlink_to(original)
        with self.assertRaises((ValueError,OSError)):self.api.trash(self.rel,4,self.stamp,self.sha)
        self.assertEqual(original.read_bytes(),b"data")


if __name__=="__main__":
    unittest.main()
