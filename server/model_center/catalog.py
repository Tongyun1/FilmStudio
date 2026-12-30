"""Public repository metadata. A submitted URL is parsed, never fetched verbatim."""
import hashlib
import json
import re
from pathlib import PurePosixPath
from urllib.parse import urlsplit, parse_qs, quote, unquote

import requests

KINDS = ["diffusion_models", "text_encoders", "vae", "loras", "vae_approx",
         "latent_upscale_models", "checkpoints", "clip_vision", "controlnet",
         "upscale_models", "audio_encoders", "embeddings", "model_patches", "mmaudio", "seedvr2", "interpolation_models"]
ALIASES = {"unet":"diffusion_models","clip":"text_encoders","lora":"loras",
           "frame_interpolation":"interpolation_models"}
SOURCES = ("Hugging Face","ModelScope","Civitai")
HOSTS = ("huggingface.co","modelscope.cn","civitai.com")
EXT = (".safetensors",".gguf")



def safe_path(value):
    return isinstance(value,str) and len(value)<600 and all(
        p and len(p.encode())<=245 and not p.startswith(".") and not re.search(r'[\x00-\x1f\\:]',p)
        for p in value.split("/"))


def fingerprint(s):
    return hashlib.sha256(s.encode()).hexdigest()


def fetch(url, *, params=None, body=None, stream=False, headers=None):
    # Restrict outbound requests to known repositories and their public download CDNs.
    host = urlsplit(url).hostname
    s=requests.Session()
    s.trust_env=False
    try:
        link=url.replace("https://huggingface.co/","https://hf-mirror.com/")
        for attempt in range(7):
            parsed=urlsplit(link)
            h=parsed.hostname or ""
            if (parsed.scheme!="https" or parsed.port not in (None,443) or parsed.username
                or not (h in HOSTS or h=="hf-mirror.com" or h.endswith((".huggingface.co",".hf.co",".hf-mirror.com",".modelscope.cn",
                      ".aliyuncs.com",".civitai.com",".civitai.net",".r2.cloudflarestorage.com",".amazonaws.com")))):
                raise ValueError("不支持该下载域名，未跟随跳转")
            first=attempt==0
            r=s.request("PUT" if first and body else "GET",link,params=params if first else None,
                        json=body if first else None,headers=headers,allow_redirects=False,
                        stream=True,timeout=(6,35 if stream else 15))
            if r.is_redirect:
                link=requests.compat.urljoin(r.url,r.headers["Location"])
                r.close()
                continue
            if r.status_code in (401,403):
                r.close()
                raise ValueError("仓库要求授权或拒绝访问，请选公开文件")
            if r.status_code==404:
                r.close()
                raise ValueError("仓库或版本不存在，请检查来源")
            if not r.ok:
                r.close()
                raise requests.RequestException("HTTP "+str(r.status_code))
            if stream:
                return r
            with r:
                data=bytearray()
                for chunk in r.iter_content(65536):
                    data.extend(chunk)
                    if len(data)>32*1024*1024:
                        raise ValueError("仓库索引过大，请缩小检索范围")
                return json.loads(data)
        raise ValueError("下载跳转过多")
    except requests.RequestException as e:
        error=type(e).__name__
        if isinstance(e,requests.RequestException) and str(e).startswith("HTTP "):
            error=str(e)
    raise ValueError(f"{host} 连接失败 ({error})，请稍后重试")


def parse(source,query):
    q=query.strip()
    if source not in SOURCES or not q or len(q)>1200:
        raise ValueError("请填写关键词、仓库 ID 或公开链接")
    rev=None
    path=""
    if "://" in q:
        u=urlsplit(q)
        host=(u.hostname or "").removeprefix("www.")
        if u.scheme!="https" or host not in HOSTS or u.username or u.port:
            raise ValueError("仅支持 Hugging Face、ModelScope 和 Civitai 的 HTTPS 链接")
        source=SOURCES[HOSTS.index(host)]
        parts=unquote(u.path.strip("/")).split("/")
        if source=="Civitai":
            if parts[:3]==["api","download","models"] and len(parts)==4:
                q="v"+parts[3]
            elif parts[0]=="models" and len(parts)>=2:
                vid=parse_qs(u.query).get("modelVersionId")
                q="v"+vid[0] if vid else parts[1]
            else:
                raise ValueError("请输入 Civitai 模型页面或下载链接")
            if not re.fullmatch(r"v?\d+",q):
                raise ValueError("Civitai ID 无效")
        else:
            if source=="ModelScope" and parts[0]=="models":
                parts=parts[1:]
            q="/".join(parts[:2])
            if len(parts)>2:
                if len(parts)<4 or parts[2] not in ("resolve","blob","tree","files"):
                    raise ValueError("不支持该链接格式")
                rev=parts[3]
                path="/".join(parts[4:])
                if not re.fullmatch(r"[A-Za-z0-9_][\w.-]{0,99}",rev) or (path and not safe_path(path)):
                    raise ValueError("链接中的文件路径无效")
    if "/" in q and (source=="Civitai" or not re.fullmatch(r"[\w-][\w.-]*/[\w-][\w.-]*",q)):
        raise ValueError("仓库格式为 owner/repo")
    return source,q,rev,path


def search(source,q):
    if source==SOURCES[0]:
        rows=fetch("https://huggingface.co/api/models",params={"search":q,"limit":18})
        return [(r["id"],r["id"],r.get("downloads",0)) for r in rows]
    if source==SOURCES[1]:
        rows=fetch("https://modelscope.cn/api/v1/models",body={"Name":q,"PageSize":18,"PageNumber":1,"SortBy":"Default"})
        return [(r["Path"]+"/"+r["Name"],r["Path"]+"/"+r["Name"],r.get("Downloads",0))
                for r in rows["Data"]["Models"]]
    rows=fetch("https://civitai.com/api/v1/models",params={"query":q,"limit":12,"nsfw":"false"})
    return [(str(r["id"]),r["name"],r.get("stats",{}).get("downloadCount",0)) for r in rows["items"]]


def classify(path):
    for item in reversed(path.lower().split("/")[:-1]):
        name=ALIASES.get(item,item)
        if name in KINDS:
            return name
    filename=PurePosixPath(path).name.lower()
    for hint,kind in [("lora","loras"),("controlnet","controlnet"),("tae","vae_approx"),
                      ("vae","vae"),("umt5","text_encoders"),("t5xxl","text_encoders"),
                      ("clip_vision","clip_vision"),("clip_l","text_encoders"),
                      ("unet","diffusion_models"),("upscal","upscale_models")]:
        if hint in filename:
            return kind
    return ""


def describe(text):
    text=text.lower()
    precision=re.search(r'(?:bf16|fp(?:32|16|8|4)|int[84]|nvfp4|w6a8|q[2-8](?:_[0-9klsm]+){0,2}|e4m3fn)',text)
    family=re.search(r'(?:wan[ _-]?2[._-]?[12]|sdxl|stable.diffusion|flux[.0-9]*|mini.?max.?h3|ltx[.0-9-]*|hunyuan|qwen|z.image)',text)
    return " · ".join(i.group().upper() for i in (family,precision) if i)


def files(source,repo,rev=None,path=""):
    entries=[]
    def add(name,sha,n,url,kind="",family=""):
        if not safe_path(name) or not name.lower().endswith(EXT):
            return
        if path and name!=path and not name.startswith(path+"/"):
            return
        if not re.fullmatch(r"[a-fA-F0-9]{64}",sha or "") or not n:
            return
        if not 0 < int(n) < 1024**4:return
        base=PurePosixPath(name).name
        if re.search(r"-\d{5}-of-\d{5}",base):
            return
        key=fingerprint(source+repo+name+sha)
        folder_kind = classify(name)
        if not folder_kind and repo.rsplit("/",1)[-1].lower()=="frame_interpolation":
            folder_kind="interpolation_models"
        entries.append(dict(id=key,name=base,path=name,source=source,repo=repo,sha=sha.lower(),
                            size=int(n),url=url,kind=kind or folder_kind,
                            detail=describe(repo+"/"+name) or family))
    if source==SOURCES[0]:
        route=quote(repo)+("/revision/"+quote(rev) if rev else "")
        data=fetch("https://huggingface.co/api/models/"+route,params={"blobs":"true"})
        for f in data["siblings"]:
            name=f["rfilename"]
            add(name,(f.get("lfs") or {}).get("sha256"),f.get("size"),
                f'https://huggingface.co/{quote(repo)}/resolve/{data["sha"]}/{quote(name)}')
    elif source==SOURCES[1]:
        rev=rev or "master"
        rows=fetch("https://modelscope.cn/api/v1/models/"+quote(repo)+"/repo/files",
                   params={"Revision":rev,"Recursive":"true"})
        for f in (rows.get("Data") or {}).get("Files",[]):
            name=f["Path"]
            add(name,f.get("Sha256"),f.get("Size"),
                f'https://modelscope.cn/models/{quote(repo)}/resolve/{quote(rev)}/{quote(name)}')
    else:
        base="https://civitai.com/api/v1/"
        if repo.startswith("v"):
            v=fetch(base+"model-versions/"+repo[1:])
            versions=[v]; model=v.get("model",{})
        else:
            model=fetch(base+"models/"+repo)
            versions=model.get("modelVersions",[])
        kind={"Checkpoint":"checkpoints","LORA":"loras","LoCon":"loras","VAE":"vae",
              "Controlnet":"controlnet","Upscaler":"upscale_models"}.get(model.get("type"),"")
        for v in versions:
            for f in v.get("files",[]):
                url=f.get("downloadUrl","")
                if urlsplit(url).hostname!="civitai.com":continue
                file_kind=classify(f["name"]) or kind
                if f.get("type")=="VAE":file_kind="vae"
                if (f["name"].lower().startswith("wan") and "vae" not in f["name"].lower()
                    and kind=="checkpoints" and "ti2v" in f["name"].lower()):file_kind="diffusion_models"
                add(f["name"],f.get("hashes",{}).get("SHA256"),round(f["sizeKB"]*1024),
                    url,file_kind,v.get("baseModel",""))
                if entries and entries[-1]["url"]==url:
                    entries[-1]["path"]=v["name"]+" / "+f["name"]
    return list({r["id"]:r for r in entries}.values())


def lookup(source,query):
    s,q,rev,path=parse(source,query)
    if (s=="Civitai" and re.fullmatch(r"v?\d+",q)) or "/" in q:
        return [],files(s,q,rev,path)
    repos=search(s,q)
    return [dict(id=k,name=n,source=s,downloads=int(count or 0)) for k,n,count in repos],[]


def requirements(graph):
    """Read ComfyUI's declarative model hints, widgets and API inputs, not custom code."""
    keys={"unet_name":"diffusion_models","ckpt_name":"checkpoints","vae_name":"vae",
          "lora_name":"loras","clip_vision":"clip_vision","control_net_name":"controlnet",
          "clip_name":"text_encoders","audio_encoder_name":"audio_encoders"}
    nodes={"FilmStudioLoader":"diffusion_models","UNETLoader":"diffusion_models","CheckpointLoaderSimple":"checkpoints",
           "VAELoader":"vae","CLIPLoader":"text_encoders","DualCLIPLoader":"text_encoders",
           "TripleCLIPLoader":"text_encoders","LoraLoader":"loras","LoraLoaderModelOnly":"loras",
           "ControlNetLoader":"controlnet","CLIPVisionLoader":"clip_vision",
           "ModelPatchLoader":"model_patches","AudioEncoderLoader":"audio_encoders",
           "FrameInterpolationModelLoader":"interpolation_models",
           "UpscaleModelLoader":"upscale_models","LatentUpscaleModelLoader":"latent_upscale_models"}
    found={}
    def put(name,kind,url=""):
        if not isinstance(name,str):return
        name=name.replace("\\","/")
        if not safe_path(name) or not name.lower().endswith(EXT+(".ckpt",".pt",".pth",".bin")):return
        kind=ALIASES.get(kind,kind)
        if kind not in KINDS:kind=classify(name)
        item=found.setdefault((kind,name),dict(name=name,kind=kind,url=""))
        if kind and not item["kind"]:item["kind"]=kind
        if isinstance(url,str) and url.startswith("https://") and len(url)<=1200:
            item["url"]=url.split("#")[0]
    def inspect(node):
        if not isinstance(node,dict):return
        t=node.get("type",node.get("class_type",""))
        props=node.get("properties") or {}
        if isinstance(props,dict):
            for m in props.get("models") or []:
                if isinstance(m,dict):put(m.get("name"),m.get("directory") or nodes.get(t,""),m.get("url",""))
        inputs=node.get("inputs",{})
        if isinstance(inputs,dict):
            for key,value in inputs.items():
                if key in keys or "loader" in str(t).lower() or key.startswith("clip_name"):
                    put(value,keys.get(key,nodes.get(t,"")))
        if t in nodes or "loader" in str(t).lower():
            widgets=node.get("widgets_values") or []
            for value in (widgets.values() if isinstance(widgets,dict) else widgets):
                put(value,nodes.get(t,""))
    def walk(g):
        if not isinstance(g,dict):return
        for n in g.get("nodes",[]):inspect(n)
        for n in g.values():
            if isinstance(n,dict) and "class_type" in n:inspect(n)
        for sub in (g.get("definitions") or {}).get("subgraphs",[]):walk(sub)
        if "prompt" in g:walk(g["prompt"])
    walk(graph)
    if len(found)>100:raise ValueError("工作流包含超过 100 个组件，请拆分检查")
    return list(found.values())
