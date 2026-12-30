import os
import sqlite3
import tempfile
import unittest
import tarfile
from pathlib import Path
from unittest.mock import patch,call
from server.deploy import install as d, paths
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

    def test_no_implicit_data(self):
        with self.assertRaises(ValueError): d.data_dir()
        self.assertFalse((self.root/"data").exists())

    def test_version_ordering(self):
        self.assertLess(d.parse_version("1.5.0"),d.parse_version("1.6.0-dev"))
        self.assertLess(d.parse_version("1.6.0-dev"),d.parse_version("1.6.0"))
        with self.assertRaises(ValueError):d.parse_version("dev")


class PathTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home=Path(tmp.name).resolve()
        self.entry=self.home/".local/share/filmstudio"
        self.app=self.home/"apps/电影 工坊"
        self.data=self.home/"media"
        self.args=[str(self.app), "~/media"]

    def setup_paths(self,*args):
        return paths.configure(self.home,list(args))

    def test_requires_both(self):
        for args in [[],["~/app"],["~/app",""],["","~/media"],["--saved"]]:
            with self.assertRaises((ValueError,OSError)): self.setup_paths(*args)
        self.assertFalse(any(self.home.iterdir()))

    def test_refuse_before_writing(self):
        for v in ["/", "~", "~/", "..", "~/../else", "~/foo/./bar", str(self.home), "~/app/",
                  "~/app//data", "~/bad\npath", "~/x;id", "~/$(id)", "~/.local/state/comfy-studio/x",
                  str(self.app), str(self.app/"releases"), str(self.app.parent)]:
            with self.assertRaises(ValueError,msg=v): self.setup_paths(str(self.app),v)
        self.assertFalse(any(self.home.iterdir()))

    def test_custom_and_reconnect(self):
        self.assertEqual(self.setup_paths(*self.args),self.app)
        self.assertEqual(self.entry.resolve(),self.app)
        self.assertEqual(self.setup_paths("--saved"),self.app)
        self.assertEqual(self.setup_paths(*self.args),self.app)
        with patch.object(d,"ROOT",self.app):
            self.assertEqual(d.data_dir(),self.data)
        with self.assertRaises(ValueError): self.setup_paths("~/else","~/media")
        with self.assertRaises(ValueError): self.setup_paths(str(self.app),"~/else")
        self.assertFalse((self.home/"else").exists())
        self.data.rmdir()
        with self.assertRaises(ValueError): self.setup_paths(*self.args)
        self.assertFalse(self.data.exists())

    def test_direct_data(self):
        root=self.setup_paths("~/.local/share/filmstudio","~/.local/share/filmstudio/data")
        self.assertEqual(root,self.entry)
        self.assertFalse((root/"data").is_symlink())
        self.assertEqual(paths.confirmed(root),root/"data")

    def test_legacy_adoption(self):
        release=self.entry/"releases"/("a"*64)
        release.mkdir(parents=True)
        self.entry.chmod(0o700)
        for file in ("ready","install.py"): (release/file).touch()
        for name in ("output","models"): (self.data/name).mkdir(parents=True)
        (self.entry/"current").symlink_to(release)
        for root in [release,self.entry]: (root/"data").symlink_to(self.data)
        with self.assertRaises(ValueError): self.setup_paths("--saved")
        with self.assertRaises(ValueError): self.setup_paths(str(self.entry),"~/else")
        self.assertFalse((self.entry/"paths.json").exists())
        self.assertEqual(self.setup_paths(str(self.entry),"~/media"),self.entry)
        self.assertEqual(paths.confirmed(self.entry),self.data)

    def test_preserve_unrelated(self):
        for folder in (self.data,self.app):
            folder.mkdir(parents=True)
            original=folder/"original"
            original.touch()
            with self.assertRaises(ValueError): self.setup_paths(*self.args)
            self.assertTrue(original.is_file())
            self.assertFalse(self.entry.exists())
            original.unlink()
