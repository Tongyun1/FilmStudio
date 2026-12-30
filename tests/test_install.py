import os
import sqlite3
import tempfile
import unittest
import tarfile
from pathlib import Path
from unittest.mock import patch,call
from server.deploy import install as d
from server.deploy.package import package

class DeploymentTests(unittest.TestCase):
    def setUp(self):
        t=tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.root=Path(t.name).resolve()
        self.old=self.root/"old"
        self.new=self.root/"new"
        self.old.mkdir()
        self.new.mkdir()
        p=patch.multiple(d,STATE=self.root,LEGACY=self.root/"legacy",ROOT=self.root,CURRENT=self.root/"current")
        p.start()
        self.addCleanup(p.stop)
        d.link(d.CURRENT,self.old)

    def test_payload(self):
        a=self.root/"a"
        self.assertEqual(package(a),package(self.root/"b"))
        with tarfile.open(a) as tar:
            names=tar.getnames()
            self.assertIn("scripts/hardware.py",names)
            self.assertIn("model_center/filmstudio/web/launch.js",names)
            self.assertIn("tests/test_budget.py",names)
            self.assertIn("tests/linux/test_center.py",names)
            for name in names:
                self.assertFalse(name.startswith("/") or ".." in name or "__pycache__" in name)
                self.assertFalse(name.endswith((".db",".mp4",".key",".safetensors")))

    @patch.object(d,"session",return_value=False)
    def test_download_defers(self,session):
        (d.STATE/"models").mkdir()
        db=sqlite3.connect(d.STATE/"models/queue.db")
        self.addCleanup(db.close)
        db.execute("create table jobs(state)")
        db.execute("insert into jobs values('queued')")
        db.commit()
        self.assertTrue(d.busy())
        db.execute("update jobs set state='done'")
        db.commit()
        self.assertFalse(d.busy())

    @patch.object(d,"health",return_value=True)
    @patch.object(d,"stop")
    @patch.object(d,"busy",return_value=True)
    def test_busy_keeps_service(self,busy,stop,health):
        self.assertFalse(d.activate(self.new))
        self.assertEqual(d.CURRENT.resolve(),self.old)
        stop.assert_not_called()

    @patch.object(d,"launch",side_effect=[RuntimeError("health"),None])
    @patch.object(d,"stop")
    @patch.object(d,"busy",return_value=False)
    def test_failed_switch(self,busy,stop,launch):
        with self.assertRaisesRegex(RuntimeError,"health"):d.activate(self.new)
        self.assertEqual(d.CURRENT.resolve(),self.old)
        self.assertEqual(launch.call_args_list,[call(self.new),call(self.old)])

    def test_fresh_data(self):
        self.assertEqual(d.data_dir(),self.root/"data")
        self.assertFalse((self.root/"data").is_symlink())
        self.assertEqual(d.data_dir(),self.root/"data")

    def test_existing_data(self):
        (d.LEGACY/"ComfyUI").mkdir(parents=True)
        (d.LEGACY/"model_center").mkdir()
        (d.LEGACY/"model_center/h3-lock.json").touch()
        data=self.root/"original"
        (data/"models").mkdir(parents=True)
        (data/"output").mkdir()
        (d.LEGACY/"ComfyUI/extra_model_paths.yaml").write_text("data_disk_models:\n    base_path: "+str(data)+"/models/\n")
        self.assertEqual(d.data_dir(),data)
        self.assertTrue((self.root/"data").is_symlink())

    def test_version_ordering(self):
        self.assertLess(d.parse_version("1.5.0"),d.parse_version("1.6.0-dev"))
        self.assertLess(d.parse_version("1.6.0-dev"),d.parse_version("1.6.0"))
        with self.assertRaises(ValueError):d.parse_version("dev")
