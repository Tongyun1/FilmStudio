import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[2]
for rel in ("server/model_center","model_center"):
    p=ROOT/rel
    if p.is_dir() and str(p) not in sys.path:sys.path.insert(0,str(p))

import yaml
import catalog
import center as c
import setup


class HubTests(unittest.TestCase):
    def setUp(self):
        temp=tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root=Path(temp.name)
        for attr,value in dict(ROOT=root/"models",OTHER=root/"builtin",STATE=root/"db",
                               STAGE=root/"tmp",WORKFLOWS=root/"workflows",BASE=root).items():
            p=patch.object(c,attr,value);p.start();self.addCleanup(p.stop)
        c.ROOT.mkdir()
        self.db=c.database()
        self.addCleanup(self.db.close)
        self.data=b'GGUF'+b'abc'*800
        self.f=dict(name="file.gguf",sha=hashlib.sha256(self.data).hexdigest(),size=len(self.data),
                    id="candidate",kind="diffusion_models",url="https://huggingface.co/example",
                    source="Hugging Face",path="file.gguf",repo="org/model")
        c.cache(self.db,[self.f])

    def test_components(self):
        api={"1":{"class_type":"LoraLoader","inputs":{"lora_name":"effect.safetensors"}}}
        self.assertEqual(catalog.requirements(api)[0]["kind"],"loras")
        ui={"nodes":[{"type":"UNETLoader","widgets_values":["file.gguf","default"]}]}
        result=c.inspect_flow(self.db,{"workflow":ui})
        self.assertEqual(result["needs"][0]["choice"]["id"],"candidate")
        self.assertNotIn("url",result["needs"][0]["choice"])
        self.assertEqual(catalog.classify("model_patches/f.safetensors"),"model_patches")

    def test_boundaries(self):
        for url in ["http://huggingface.co/a/b","https://untrusted.test/one",
                    "https://huggingface.co/a/b/resolve/main/../../x","https://localhost/path"]:
            with self.assertRaises(ValueError):catalog.parse("Hugging Face",url)
        with self.assertRaises(ValueError):c.destination(dict(kind="vae",name="../other.gguf"))
        (c.ROOT/"vae").symlink_to(c.ROOT.parent)
        with self.assertRaises(ValueError):c.destination(dict(kind="vae",name="file.gguf"))

    @patch.object(c,"refresh_instances")
    def test_queue(self,refresh):
        c.enqueue(self.db,[self.f])
        with self.assertRaises(ValueError):c.enqueue(self.db,[self.f])
        self.db.rollback()
        job={"id":self.f["sha"]}
        self.assertEqual(c.main(dict(job,op="pause"),self.db)["jobs"][0]["state"],"paused")
        with patch.object(c,"launch"):c.main(dict(job,op="resume"),self.db)
        c.STAGE.mkdir()
        part=c.parts(job["id"]);part.write_bytes(self.data[:20])
        class Reply:
            status_code=206
            headers={"Content-Range":f"bytes 20-{len(self.data)-1}/{len(self.data)}"}
            def iter_content(s,n):yield self.data[20:]
            def __enter__(s):return s
            def __exit__(s,*a):pass
        with patch.object(c,"fetch",return_value=Reply()) as mock:
            c.worker(self.db)
            self.assertEqual(mock.call_args.kwargs["headers"]["Range"],"bytes=20-")
        result=c.status(self.db)
        self.assertEqual(result["jobs"][0]["state"],"done")
        self.assertEqual(result["models"][0]["sha"],job["id"])
        refresh.assert_called_once()
        with self.assertRaises(ValueError):c.enqueue(self.db,[self.f])

    def test_corrupt(self):
        c.enqueue(self.db,[self.f])
        c.STAGE.mkdir()
        c.parts(self.f["sha"]).write_bytes(b'X'*len(self.data))
        c.worker(self.db)
        self.assertEqual(c.status(self.db)["jobs"][0]["state"],"failed")
        self.assertFalse(c.destination(self.f).exists())
        self.assertEqual(c.main(dict(op="cancel",id=self.f["sha"]),self.db)["jobs"],[])

    def test_interpolation(self):
        kind="interpolation_models"
        self.assertEqual(c.KINDS.count(kind),1)
        self.assertNotIn("frame_interpolation",c.KINDS)
        remote="split_files/frame_interpolation/rife.safetensors"
        files={"sha":"rev","siblings":[dict(rfilename=remote,size=42,lfs={"sha256":"a"*64})]}
        with patch.object(catalog,"fetch",return_value=files):
            candidate=catalog.files("Hugging Face","org/test")[0]
            self.assertEqual(candidate["kind"],kind)
            files["siblings"][0]["rfilename"]="rife.safetensors"
            self.assertEqual(catalog.files("Hugging Face","org/frame_interpolation")[0]["kind"],kind)
        c.cache(self.db,[candidate])
        name="slow/rife.safetensors"
        loader="FrameInterpolationModelLoader"
        hints={"models":[{"directory":"frame_interpolation","name":name}]}
        graphs=[
            {"nodes":[{"type":loader,"widgets_values":[name]}]},
            {"nodes":[{"type":loader,"widgets_values":{"model_name":name},"properties":hints}]},
            {"nodes":[{"type":"Unknown","properties":hints}]},
            {"prompt":{"1":{"class_type":loader,"inputs":{"model_name":name}}}},
        ]
        for graph in graphs:
            need,=c.inspect_flow(self.db,{"workflow":graph})["needs"]
            self.assertEqual((need["kind"],need["installed"],need["choice"]["id"]),
                             (kind,False,candidate["id"]))
        c.enqueue(self.db,[dict(id=candidate["id"],kind=kind,name=name)])
        job=json.loads(self.db.execute("select meta from jobs").fetchone()[0])
        target=c.destination(job,True)
        self.assertEqual(target,c.ROOT/kind/name)
        target.write_bytes(b"fixture")
        native=c.OTHER/"frame_interpolation"/name
        native.parent.mkdir(parents=True)
        os.link(target,native)
        self.assertEqual(len(c.installed(self.db)),1)
        for graph in graphs:
            need,=c.inspect_flow(self.db,{"workflow":graph})["needs"]
            self.assertTrue(need["installed"])
            self.assertIsNone(need["choice"])

    @patch.object(c.subprocess,"run")
    @patch.object(c.requests,"Session")
    def test_refresh(self,session,run):
        run.return_value.stdout="comfy_8188\nother\n"
        get=session.return_value.__enter__.return_value.get
        for kind,native in [("interpolation_models","frame_interpolation"),("vae","vae")]:
            c.refresh_instances(kind)
            get.assert_called_once_with("http://127.0.0.1:8188/models/"+native,timeout=3,allow_redirects=False)
            get.reset_mock()

    def test_setup_and_native_lookup(self):
        path=c.BASE/"extra_model_paths.yaml"
        backup=c.BASE/"before"
        old=c.ROOT/"interpolation_models"/"fixture.safetensors"
        old.parent.mkdir()
        old.write_bytes(self.data)
        initial=f"""data_disk_models:
    base_path: {c.ROOT}/
    interpolation_models: interpolation_models/
    mmaudio: custom/sound/
plugins:
    custom: my_plugin/  # keep
"""
        path.write_text(initial)
        setup.configure(path,c.ROOT,backup)
        updated=path.read_bytes()
        setup.configure(path,c.ROOT,backup)
        self.assertEqual(backup.read_text(),initial)
        self.assertEqual(updated,path.read_bytes())
        self.assertEqual(updated.count(b"frame_interpolation:"),1)
        self.assertIn(b"custom: my_plugin/  # keep",updated)
        self.assertEqual(old.read_bytes(),self.data)
        self.assertFalse((c.ROOT/"frame_interpolation").exists())
        code="""
import sys,folder_paths as fp
from utils.extra_config import load_extra_path_config
load_extra_path_config(sys.argv[1])
for key in ("frame_interpolation","interpolation_models"):
    assert fp.get_filename_list(key).count("fixture.safetensors")==1
    assert fp.get_full_path_or_raise(key,"fixture.safetensors")==sys.argv[2]
"""
        subprocess.run([sys.executable,"-B","-c",code,path,old],
                       cwd=ROOT/"ComfyUI",check=True)
        path.write_text(initial.replace("    mmaudio:", "    frame_interpolation: custom/rife/\n    mmaudio:"))
        setup.configure(path,c.ROOT,backup)
        setup.configure(path,c.ROOT,backup)
        mapping=yaml.safe_load(path.read_text())["data_disk_models"]
        self.assertEqual(mapping["mmaudio"],"custom/sound/")
        self.assertEqual(mapping["frame_interpolation"].splitlines(),["custom/rife/","interpolation_models/"])

    def pinned(self):
        (c.BASE/"model_center").mkdir()
        (c.BASE/"scripts").mkdir()
        path=c.destination(self.f,True)
        path.write_bytes(self.data)
        spec=dict(size=len(self.data),sha256=self.f["sha"])
        key=path.relative_to(c.ROOT).as_posix()
        (c.BASE/"scripts/wan22-lock.json").write_text(json.dumps(dict(repo="org/model",files={key:spec})))
        return path

    def test_verified_cache_and_reuse(self):
        path=self.pinned()
        self.assertEqual(c.installed(self.db)[0]["sha"],"")
        with redirect_stdout(StringIO()):
            self.assertTrue(c.verify_wan())
        with patch.object(c,"verify_weight",side_effect=AssertionError),patch.object(c.hashlib,"sha256",side_effect=AssertionError):
            self.assertEqual(c.status(self.db)["models"][0]["sha"],self.f["sha"])
        with self.assertRaisesRegex(ValueError,"复用"):
            c.enqueue(self.db,[dict(id="candidate",kind="vae")])
        self.db.rollback()
        self.assertEqual(c.status(self.db)["jobs"],[])
        replacement=path.with_suffix(".new")
        replacement.write_bytes(b"X"*len(self.data))
        t=path.stat().st_mtime_ns
        os.utime(replacement,ns=(t,t))
        replacement.replace(path)
        self.assertEqual(c.installed(self.db)[0]["sha"],"")
        with redirect_stdout(StringIO()):
            self.assertFalse(c.verify_wan())
        record,=json.loads(c.verification_path().read_text()).values()
        self.assertIn("SHA-256 不匹配",record["error"])
        self.assertNotIn("sha",record)
        self.assertEqual(path.read_bytes(),b"X"*len(self.data))
        self.assertEqual(c.status(self.db)["models"][0]["sha"],"")

    def test_change_during_and_after_verification(self):
        path=self.pinned()
        with redirect_stdout(StringIO()):
            self.assertTrue(c.verify_wan())
        path.write_bytes(b"Z"*len(self.data))
        self.assertEqual(c.installed(self.db)[0]["sha"],"")
        path.write_bytes(self.data)
        digest=hashlib.sha256()
        def replace(data):
            digest.update(data)
            path.rename(path.with_suffix(".old"))
            path.write_bytes(self.data)
        with patch.object(c.hashlib,"sha256") as factory, redirect_stdout(StringIO()):
            factory.return_value.update.side_effect=replace
            factory.return_value.hexdigest.side_effect=digest.hexdigest
            self.assertFalse(c.verify_wan())
        self.assertIn("校验期间文件已改变",c.verification_path().read_text())
        self.assertEqual(c.installed(self.db)[0]["sha"],"")

    def test_lock_change_and_invalid_cache(self):
        path=self.pinned()
        with redirect_stdout(StringIO()):
            self.assertTrue(c.verify_wan())
        lock=c.BASE/"scripts/wan22-lock.json"
        original=lock.read_text()
        lock.write_text(original.replace(self.f["sha"],"0"*64))
        self.assertEqual(c.installed(self.db)[0]["sha"],"")
        lock.write_text(original)
        c.verification_path().write_text("{")
        self.assertEqual(c.installed(self.db)[0]["sha"],"")
        path.write_bytes(b"short")
        with redirect_stdout(StringIO()):
            self.assertFalse(c.verify_wan())
        self.assertIn("大小不符",c.verification_path().read_text())
        self.assertEqual(path.read_bytes(),b"short")

if __name__=="__main__":unittest.main()
