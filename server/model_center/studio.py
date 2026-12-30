"""Prepare editable, native ComfyUI graphs. Never queue a generation."""
import hashlib
import json
import os
import subprocess
import tempfile
import uuid
from pathlib import Path

import requests

BASE = Path(__file__).resolve().parents[1]
DATA = (BASE/"data").resolve()
PRESETS = {
    "wan-fast": ("Wan 2.2 · 图生视频 · 快速试片", "01 图生视频·快速试片.json"),
    "wan-quality": ("Wan 2.2 · 图生视频 · 质量优先", "02 图生视频·质量优先.json"),
    "h3-i2v": ("MiniMax H3 · 图生视频", "video_minimax_h3_i2v.json"),
    "h3-t2v": ("MiniMax H3 · 文生视频", "video_minimax_h3_t2v.json"),
    "h3-r2v": ("MiniMax H3 · 参考图生视频", "video_minimax_h3_r2v.json"),
}
ROLES = {
    "model": ("主模型", "UNETLoader", "unet_name", "MODEL"),
    "clip": ("文本编码器", "CLIPLoader", "clip_name", "CLIP"),
    "vae": ("视频 VAE", "VAELoader", "vae_name", "VAE"),
    "audio": ("音频 VAE", "VAELoader", "vae_name", "VAE"),
    "lora": ("加速 LoRA", "LoraLoaderModelOnly", "lora_name", None),
    "upscale": ("潜空间超分", "LatentUpscaleModelLoader", "model_name", None),
}


def catalog():
    files = json.loads(Path(__file__).with_name("h3-lock.json").read_text())
    wan = json.loads((BASE/"scripts/wan22-lock.json").read_text())
    for path, spec in wan["files"].items():
        kind, name = path.split("/")
        files[name] = dict(name=name, kind=kind, path=path, size=spec["size"], sha=spec["sha256"],
                           repo=wan["repo"], source="Hugging Face", detail="Wan 2.2",
                           id=hashlib.sha256(("wan22/"+path+spec["sha256"]).encode()).hexdigest(),
                           url="https://huggingface.co/{repo}/resolve/{revision}/split_files/".format(**wan)+path)
    return files


def options(key):
    if key.startswith("wan-"):
        return dict(model=["wan2.2_ti2v_5B_fp16.safetensors"],
                    clip=["umt5_xxl_fp8_e4m3fn_scaled.safetensors"], vae=["wan2.2_vae.safetensors"])
    ref = key == "h3-r2v"
    variant = "ref2va" if ref else "fl2va"
    return dict(model=[f"minimax_h3_{variant}_{s}.safetensors" for s in
                       ("pruned_fp8_scaled", "pruned_bf16", "bf16")],
                clip=[f"qwen3vl_32b_minimax_h3_{s}.safetensors" for s in ("nvfp4_awq", "bf16")],
                vae=["minimax_h3_video_vae_fp16.safetensors"], audio=["minimax_h3_audio_vae_fp32.safetensors"],
                lora=["minimax_h3_ref2v_turbo_4step_v0.1_comfyui_bf16.safetensors" if ref else
                      "minimax_h3_fl2v_turbo_8step_v1.0_comfyui_bf16.safetensors"],
                upscale=["minimax_h3_latent_upscaler_3d_v1_bf16.safetensors"])


def profiles(files, installed):
    def describe(name):
        f = files[name]
        found = [x for x in installed if x["kind"] == f["kind"] and x["name"] == name]
        state = "missing" if not found else ("ready" if len(found)==1 and found[0]["sha"]==f["sha"] else "conflict")
        return dict(name=name, size=f["size"], sha=f["sha"], kind=f["kind"], id=f["id"], state=state)
    return [dict(id=k, title=title, slots=[dict(id=r, title=ROLES[r][0], choices=[describe(n) for n in names])
            for r,names in options(k).items()]) for k,(title,_) in PRESETS.items()]


def validate(key, chosen, cards):
    if key not in PRESETS or not isinstance(chosen, dict):
        raise ValueError("请选择支持的模型和工作流")
    allowed = options(key)
    if set(allowed)!=set(chosen) or any(chosen[r] not in names for r,names in allowed.items()):
        raise ValueError("组件与所选模型不兼容，请重新选择")
    limit = 8
    if not isinstance(cards,list) or not 1<=len(cards)<=limit or any(
            type(c)!=int or not 0<=c<=255 for c in cards) or sorted(set(cards))!=cards:
        raise ValueError(f"此模板支持 1 至 {limit} 张不同的显卡")
    # CUDA_VISIBLE_DEVICES remaps physical cards to 0..N-1 in sorted order.
    return {role:min(i,len(cards)-1) for i,role in enumerate(("model","clip","vae","audio")) if role in allowed}


def read_template(key):
    name=PRESETS[key][1]
    if key.startswith("wan-"):
        path=BASE/"workflows"/name
    else:
        from importlib.util import find_spec
        pkg=find_spec("comfyui_workflow_templates_json")
        if pkg is None:raise ValueError("未安装 ComfyUI 工作流模板")
        path=Path(next(iter(pkg.submodule_search_locations)))/"templates"/name
    if not path.is_file() or path.is_symlink():raise ValueError("模板不可用 "+name)
    return json.loads(path.read_text())


def graphs(root):
    return [root]+root.get("definitions",{}).get("subgraphs",[])


def insert_device(graph, node, kind, index, card, column):
    nested="state" in graph
    state=graph["state"] if nested else graph
    nk,lk=("lastNodeId","lastLinkId") if nested else ("last_node_id","last_link_id")
    state[nk]+=1
    state[lk]+=1
    nid,lid=state[nk],state[lk]
    output=node["outputs"][0]
    edges=output["links"]
    if not edges or output["type"]!=kind:raise ValueError("加载器输出已变化")
    changed=[]
    for link in graph["links"]:
        if nested and link["origin_id"]==node["id"] and link["origin_slot"]==0:
            link["origin_id"]=nid
            changed.append(link["id"])
        if not nested and link[1:3]==[node["id"],0]:
            link[1]=nid
            changed.append(link[0])
    if sorted(changed)!=sorted(edges):raise ValueError("模板连接不完整")
    output["links"]=[lid]
    graph["links"].append(dict(id=lid,origin_id=node["id"],origin_slot=0,target_id=nid,
                                target_slot=0,type=kind) if nested else [lid,node["id"],0,nid,0,kind])
    name={"MODEL":"SelectModelDevice","VAE":"SelectVAEDevice","CLIP":"SelectCLIPDevice"}[kind]
    base=[n for n in graph["nodes"] if not n["type"].startswith("Select")]
    x=min(n["pos"][0] for n in base)
    y=max(n["pos"][1]+n["size"][1] for n in base)
    device=f"gpu:{index}"
    graph["nodes"].append(dict(id=nid,type=name,title=f"{kind} → GPU {card}",pos=[x+column*365,y+110],
          size=[320,82],flags={},order=len(graph["nodes"]),mode=0,
          inputs=[dict(name=kind.lower(),type=kind,link=lid)],
          outputs=[dict(name=kind,type=kind,links=edges,slot_index=0)],
          properties={"Node name for S&R":name,"cnr_id":"comfy-core"},
          widgets_values=[device],widgets_values_named={"device":device}))


def backend(chosen, cards, native=False):
    if native:
        return "native"
    if chosen["model"] in {"minimax_h3_fl2va_pruned_fp8_scaled.safetensors",
                           "minimax_h3_ref2va_pruned_fp8_scaled.safetensors"}:
        return "diffusers"
    if len(cards)>1 and chosen["model"]=="wan2.2_ti2v_5B_fp16.safetensors":
        return "wan"
    return "native"


def configure(root, chosen, cards, mapping, native=False):
    engine=backend(chosen,cards,native)
    root.setdefault("extra",{})["filmstudio_engine"]=engine
    seen=set()
    replacements={}
    for g in graphs(root):
        for n in list(g["nodes"]):
            for role, value in chosen.items():
                _, loader, widget, kind=ROLES[role]
                if n["type"]!=loader:continue
                old=n["widgets_values"][0]
                if loader=="VAELoader" and ("audio" in old)!=(role=="audio"):continue
                if role in seen:raise ValueError("模板存在重复的组件，请检查模板版本")
                seen.add(role)
                replacements[old]=value
                n["widgets_values"][0]=value
                if "widgets_values_named" in n:n["widgets_values_named"][widget]=value
                if old!=value:n["properties"].pop("models",None)
                if role=="model" and engine!="native":
                    n["type"]="FilmStudioLoader"
                    n["title"]=("Diffusers · " if engine=="diffusers" else "Wan · ")+f"{len(cards)} 卡采样"
                    n["properties"].update({"Node name for S&R":"FilmStudioLoader","cnr_id":"filmstudio"})
                if kind and len(cards)>1:
                    idx=mapping[role]
                    insert_device(g,n,kind,idx,cards[idx],list(mapping).index(role))
                break
    if seen!=set(chosen):raise ValueError("模板缺少模型加载器，请检查模板版本")
    # Exposed subgraph widgets override child loader values in new frontends.
    for n in root["nodes"]:
        for values in [n.get("widgets_values",[]),n.get("widgets_values_named",{})]:
            for i in (range(len(values)) if isinstance(values,list) else values):
                if isinstance(values[i],str):values[i]=replacements.get(values[i],values[i])
    return root


def h3_defaults(root, key, chosen):
    prompt = ("A single continuous cinematic wildlife shot, filmed at eye level with a 100 mm lens. "
              "A wild red fox in a snowy pine forest at sunrise, close medium portrait. Frost clings to the "
              "fine orange guard hairs, tiny flakes drift through warm rim light against deep blue shadows. "
              "The fox starts in profile, then turns toward the camera, ears pricking up at a distant sound. "
              "It blinks and exhales a small cloud of mist into the cold air. Slow subtle camera push in. "
              "Photoreal documentary footage. Natural sound: soft gusts of wind through snowy branches, "
              "one distant bird chirp, a quiet fox sniff. No voices or music.")
    for n in root["nodes"]:
        named=n.get("widgets_values_named",{})
        if "unet_name" in named and "prompt" in named:
            for field,value in {"prompt":prompt,"value":False,"value_2":8,"value_1":5}.items():
                idx=list(named).index(field)
                if n["widgets_values"][idx]!=named[field]:
                    raise ValueError("H3 工作流控件顺序已变化，请更新模板适配")
                named[field]=n["widgets_values"][idx]=value
        if n["type"]=="PrimitiveStringMultiline" and key=="h3-r2v":
            named["value"]=n["widgets_values"][0]=(
                "A wildlife shot of the red fox from <Picture 1> and <Picture 2> in a snowy pine forest "
                "at sunrise. It slowly turns and looks at the camera. Gentle wind and quiet forest sounds.")
        if n["type"]=="SaveVideo":
            named["filename_prefix"]=n["widgets_values"][0]="电影工坊/MiniMaxH3/"+key
        if n["type"]=="MarkdownNote" and "## [MiniMax H3]" in n["widgets_values"][0]:
            intro="请先上传图片并改写提示词。" if key!="h3-t2v" else "改写提示词，或直接运行雪林赤狐示例。"
            text=("## MiniMax H3 · 电影工坊\n\n"+intro+
                  "\n\n建议先用 5 秒、24 fps，预览时关闭超分。"+
                  "\n\n请保持 **turbo_mode 关闭**，避免合并加速 LoRA 时显存不足。"+
                  "\n\n长片可尝试开启 **enable_context_windows**。输出到电影工坊/MiniMaxH3。")
            n["widgets_values"][0]=text
            for field in ("value","text"):
                if field in named:named[field]=text
        if n["type"]=="MarkdownNote" and "## Model Links" in n["widgets_values"][0]:
            text="## 电影工坊 · MiniMax H3\n\n"+"\n\n".join(f"**{ROLES[r][0]}** · {v}" for r,v in sorted(chosen.items()))
            n["widgets_values"][0]=text
            for field in ("value","text"):
                if field in named:named[field]=text
    for g in graphs(root)[1:]:
        root["last_node_id"]=max(root["last_node_id"],g["state"]["lastNodeId"])
        root["last_link_id"]=max(root["last_link_id"],g["state"]["lastLinkId"])


def check_live(port,cards,root,chosen):
    if type(port)!=int or port not in range(8188,8192):raise ValueError("实例端口无效")
    raw=subprocess.check_output(["curl","--noproxy","*","-fsS","--unix-socket",
        str(Path.home()/".local/state/comfy-studio/studio-v2.sock"),"http://localhost/api/status"],timeout=12)
    if not any(i["port"]==port and i["status"]=="就绪" and i["gpus"]==cards for i in json.loads(raw)["instances"]):
        raise ValueError("工作台已变化，请重新选择显卡")
    with requests.Session() as s:
        s.trust_env=False
        def get(path):
            r=s.get(f"http://127.0.0.1:{port}/api/"+path,timeout=15,allow_redirects=False)
            if r.status_code!=200:raise ValueError("工作台无法读取 "+path)
            return r.json()
        if not any(x.endswith("/filmstudio/launch.js") for x in get("extensions")):
            raise ValueError("工作台未加载电影工坊扩展，请检查服务器安装")
        info=get("object_info")
        skip={"MarkdownNote","Note"} | {g["id"] for g in graphs(root)[1:]}
        missing={n["type"] for g in graphs(root) for n in g["nodes"]}-skip-set(info)
        if missing:raise ValueError("工作台缺少节点 "+", ".join(sorted(missing)))
        def accepts(node,field,value):
            spec=info[node]["input"]["required"][field]
            opts=spec[0] if isinstance(spec[0],list) else spec[1]["options"]
            if value not in opts:raise ValueError(f"{node} 未识别 {value}")
        for role,name in chosen.items():
            _,loader,widget,_=ROLES[role]
            accepts("FilmStudioLoader" if role=="model" and root["extra"]["filmstudio_engine"]!="native" else loader,widget,name)
        for g in graphs(root):
            for n in g["nodes"]:
                if n["type"] in {"SelectCLIPDevice","SelectVAEDevice","SelectModelDevice"}:
                    accepts(n["type"],"device",n["widgets_values"][0])


def publish(folder,root,key,cards):
    root["extra"]["filmstudio"]=dict(preset=key,cards=cards)
    digest=hashlib.sha256(json.dumps(root,sort_keys=True).encode()).hexdigest()[:20]
    root["id"]=str(uuid.uuid5(uuid.NAMESPACE_URL,"filmstudio/"+digest))
    body=json.dumps(root,ensure_ascii=False,indent=2).encode()
    tag=key+"-"+digest
    folder.mkdir(exist_ok=True,parents=True)
    with tempfile.NamedTemporaryFile(dir=folder) as tmp:
        tmp.write(body)
        tmp.flush()
        for suffix in ("","-"+uuid.uuid4().hex[:8]):
            name="FilmStudio-"+tag+suffix+".json"
            path=folder/name
            try:
                os.link(tmp.name,path)
            except FileExistsError:
                if path.is_symlink() or path.read_bytes()!=body:continue
            return dict(filename=name)
    raise ValueError("保留同名文件，请重试")


def handle(req,files,installed):
    data=profiles(files,installed)
    if req["op"]=="profiles":return dict(profiles=data)
    key,chosen,cards=req.get("preset"),req.get("components"),req.get("gpus")
    mapping=validate(key,chosen,cards)
    profile=next(p for p in data if p["id"]==key)
    for slot in profile["slots"]:
        selected=next(f for f in slot["choices"] if f["name"]==chosen[slot["id"]])
        if selected["state"]!="ready":raise ValueError("缺失或未校验的组件 "+selected["name"])
    native=req.get("native",False)
    if type(native) is not bool:
        raise ValueError("无效的推理模式")
    root=configure(read_template(key),chosen,cards,mapping,native)
    if root["extra"]["filmstudio_engine"]=="diffusers":
        mod=BASE/"runtimes/diffusers-0.44.0/diffusers/models/transformers/transformer_minimax_h3.py"
        if not mod.is_file():
            raise ValueError("Diffusers 环境缺失，请在工作台切换到 ComfyUI 原生模式")
    if key.startswith("h3-"):h3_defaults(root,key,chosen)
    check_live(req["port"],cards,root,chosen)
    return publish(DATA/"user"/str(req["port"])/"default/workflows",root,key,cards)
