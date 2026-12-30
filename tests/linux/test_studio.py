"""Tests run against the five templates installed on the server. No model loads."""
import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
ROOT=Path(__file__).resolve().parents[2]
for rel in ("server/model_center","model_center"):
    p=ROOT/rel
    if p.is_dir() and str(p) not in sys.path:sys.path.insert(0,str(p))
import catalog
import center
import studio as s


class StudioTests(unittest.TestCase):
    def test_placement_and_edges(self):
        for key in s.PRESETS:
            values={k:v[0] for k,v in s.options(key).items()}
            for cards in ([0], [4,6], [0,3,7], [0,1,2,3], list(range(8))):
                routes=s.validate(key,values,cards)
                graph=s.configure(s.read_template(key),values,cards,routes)
                loaders=[n["type"] for g in s.graphs(graph) for n in g["nodes"] if n["type"] in ("FilmStudioLoader","UNETLoader")]
                self.assertEqual(loaders,["FilmStudioLoader" if len(cards)>1 or key.startswith("h3") else "UNETLoader"])
                fallback=s.configure(s.read_template(key),values,cards,routes,native=True)
                self.assertEqual(fallback["extra"]["filmstudio_engine"],"native")
                self.assertFalse(any(n["type"]=="FilmStudioLoader" for sub in s.graphs(fallback) for n in sub["nodes"]))
                self.assertIn(values["model"],[r["name"] for r in catalog.requirements(graph) if r["kind"]=="diffusion_models"])
                selectors=[]
                for g in s.graphs(graph):
                    ids=[n["id"] for n in g["nodes"]]
                    self.assertEqual(len(set(ids)),len(ids))
                    edges={}
                    for link in g["links"]:
                        if isinstance(link,dict):
                            edges[link["id"]]=(link["origin_id"],link["target_id"])
                        else:edges[link[0]]=(link[1],link[3])
                    self.assertEqual(len(edges),len(g["links"]))
                    for n in g["nodes"]:
                        if n["type"] not in ("SelectVAEDevice","SelectCLIPDevice","SelectModelDevice"):continue
                        selectors.append(n["widgets_values"][0])
                        self.assertEqual(edges[n["inputs"][0]["link"]][1],n["id"])
                        for link in n["outputs"][0]["links"]:self.assertEqual(edges[link][0],n["id"])
                self.assertCountEqual(selectors,[] if len(cards)==1 else [f"gpu:{i}" for i in routes.values()])

    def test_backend(self):
        for key in ("h3-t2v","h3-r2v","h3-i2v"):
            for i,model in enumerate(s.options(key)["model"]):
                self.assertEqual(s.backend({"model":model},[0,1]),"native" if i else "diffusers")

    def test_all_profile_files(self):
        files=s.catalog()
        profiles=s.profiles(files,list(files.values()))
        self.assertEqual(len(profiles),5)
        for p in profiles:
            for slot in p["slots"]:
                self.assertTrue(all(f["state"]=="ready" for f in slot["choices"]))
        self.assertEqual(s.profiles(files,[])[0]["slots"][0]["choices"][0]["state"],"missing")
        self.assertEqual(s.profiles(files,list(files.values())*2)[0]["slots"][0]["choices"][0]["state"],"conflict")

    def test_reject(self):
        key="wan-fast"
        values={k:v[0] for k,v in s.options(key).items()}
        for cards in ([],[256],[0,0],[3,1],[True],list(range(9))):
            with self.assertRaises(ValueError):s.validate(key,values,cards)
        with self.assertRaises(ValueError):s.validate(key,{**values,"model":"../fake"},[1])
        with self.assertRaises(ValueError):s.validate(key,{**values,"vae":"minimax_h3_video_vae_fp16.safetensors"},[1])
        with self.assertRaises(ValueError):s.check_live(80,[1],{},{})

    def test_named_and_positional_widgets(self):
        for key in ("h3-t2v","h3-i2v"):
            values={k:v[-1] for k,v in s.options(key).items()}
            g=s.configure(s.read_template(key),values,[3],s.validate(key,values,[3]))
            s.h3_defaults(g,key,values)
            inner=s.graphs(g)[1]
            outer=next(n for n in g["nodes"] if n["type"]==inner["id"])
            self.assertFalse(outer["widgets_values_named"]["value"])
            for name in values.values():
                self.assertIn(name,outer["widgets_values"])
                self.assertIn(name,outer["widgets_values_named"].values())
                self.assertTrue(any(name in n.get("widgets_values",[]) for n in inner["nodes"]))

    def test_save_without_overwrite(self):
        graph=s.read_template("wan-fast")
        with tempfile.TemporaryDirectory() as tmp:
            dest=Path(tmp)
            first=s.publish(dest,copy.deepcopy(graph),"wan-fast",[1])
            self.assertEqual(first,s.publish(dest,copy.deepcopy(graph),"wan-fast",[1]))
            p=dest/first["filename"]
            p.write_text("my edits")
            self.assertNotEqual(first,s.publish(dest,copy.deepcopy(graph),"wan-fast",[1]))
            self.assertEqual(p.read_text(),"my edits")

    @patch.object(catalog.requests,"Session")
    def test_no_proxy_fallback(self,session):
        session.return_value.request.side_effect=catalog.requests.ConnectionError()
        with self.assertRaises(ValueError):catalog.fetch("https://huggingface.co/files/example",stream=True)
        session.assert_called_once()
        self.assertFalse(session.return_value.trust_env)
        session.return_value.request.assert_called_once()
        self.assertEqual(session.return_value.request.call_args.args[1],"https://hf-mirror.com/files/example")

    @patch.object(center,"lookup")
    def test_domestic_mirror_pin(self,lookup):
        file=next(iter(s.catalog().values()))
        candidate={**file,"url":"https://modelscope.cn/model","sha":"wrong"}
        lookup.return_value=([],[candidate])
        self.assertEqual(center.domestic_source(file),file)
        candidate["sha"]=file["sha"]
        self.assertEqual(center.domestic_source(file)["source"],"ModelScope")


if __name__=="__main__":
    unittest.main()
