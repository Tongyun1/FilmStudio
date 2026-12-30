"""Install the pinned pure-Python wheel outside the ComfyUI environment."""
import base64
import csv
import hashlib
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import zipfile

NAME="diffusers-0.44.0"
WHEEL=NAME+"-py3-none-any.whl"
SHA="7e3237c05c099b384ea444dcebe9a0b338c4c1a56c4b14c55221a36190543b1d"
ROOT=Path(__file__).resolve().parents[1]/"runtimes"


def check(folder):
    with (folder/(NAME+".dist-info")/"RECORD").open() as entries:
        for name,checksum,size in csv.reader(entries):
            if not checksum:continue
            data=(folder/name).read_bytes()
            digest=base64.urlsafe_b64encode(hashlib.sha256(data).digest()).decode().rstrip("=")
            if checksum!="sha256="+digest or len(data)!=int(size):
                raise ValueError("文件校验失败 "+name)
    if os.environ.get("CUDA_VISIBLE_DEVICES") == "":
        # Triton initializes a driver on import. Defer that check to the chosen GPU.
        import ast
        mod=folder/"diffusers/models/transformers/transformer_minimax_h3.py"
        if not any(isinstance(n,ast.ClassDef) and n.name=="MiniMaxH3TransformerBlock"
                   for n in ast.parse(mod.read_bytes()).body):
            raise ValueError("缺少 H3 运行模块")
        return
    subprocess.run([sys.executable,"-I","-c",
        "import sys;sys.path.insert(0,sys.argv[1]);from diffusers.models.transformers.transformer_minimax_h3 import MiniMaxH3TransformerBlock",str(folder)],
        env=dict(os.environ,HF_HUB_OFFLINE="1"),check=True)


def install():
    os.umask(0o077)
    ROOT.mkdir(exist_ok=True)
    dest=ROOT/NAME
    if dest.exists():
        check(dest)
        return
    op=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for host in ("pypi.tuna.tsinghua.edu.cn","mirrors.aliyun.com"):
        base="https://"+host+("/pypi" if host=="mirrors.aliyun.com" else "")+"/simple/diffusers/"
        try:
            page=op.open(base,timeout=20).read().decode()
            href=next(h for h in re.findall('href="([^"]+)"',page) if h.endswith("/"+WHEEL+"#sha256="+SHA))
            url=urllib.parse.urljoin(base,href)
            if not url.startswith("https://"+host+"/"):raise ValueError("镜像域名错误")
            data=op.open(url,timeout=60).read(16*1024**2)
            if hashlib.sha256(data).hexdigest()!=SHA:raise ValueError("安装包校验失败")
            break
        except (OSError,StopIteration):
            continue
    else:
        raise ValueError("无法从国内镜像获取 Diffusers")
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        stage=Path(tmp)/NAME
        with zipfile.ZipFile(io.BytesIO(data)) as wheel:wheel.extractall(stage)
        check(stage)
        stage.rename(dest)


if __name__=="__main__":
    install()
    print("PASS",NAME)
