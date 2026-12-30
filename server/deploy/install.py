"""Unprivileged Linux deployment. Run from an authenticated, digest-checked payload."""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request
import urllib.parse
import zipfile

HOME = Path.home()
ROOT = HOME / ".local/share/filmstudio"
STATE = HOME / ".local/state/comfy-studio"
CURRENT = ROOT / "current"
LEGACY = ROOT / "legacy"  # Optional administrator-provided link to a 1.4 installation.
SOURCE = Path(__file__).resolve().parent
COMMIT = "b1236404b5548be324833da7504bf4152eface82"
UV = "uv-0.12.9-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl"
UV_SHA = "5badfd805fd88bf99b4b4f044f6e8f762f1892cab27477f4427bb473e93dd049"
MIRRORS = ["https://mirrors.aliyun.com/pypi/simple", "https://pypi.tuna.tsinghua.edu.cn/simple"]
PANEL = "filmstudio_v2"
SOCKET = STATE / "studio-v2.sock"


def run(*args, **kw):
    return subprocess.run([str(x) for x in args], check=True, **kw)


def read(*args):
    return run(*args, stdout=subprocess.PIPE, text=True, timeout=20).stdout.strip()


def note(text):
    print(text, flush=True)
    (ROOT/"progress").write_text(text+"\n")


def link(path, dest):
    tmp = path.with_name("."+path.name+".next")
    tmp.unlink(missing_ok=True)
    tmp.symlink_to(dest)
    os.replace(tmp, path)


@contextlib.contextmanager
def lock(path):
    with path.open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def preflight():
    if platform.system()!="Linux" or platform.machine()!="x86_64":
        raise ValueError("当前安装包支持 Linux x86_64")
    missing=[s for s in ("git","tmux","rsync","curl","nvidia-smi","bash") if not shutil.which(s)]
    if missing: raise ValueError("服务器缺少系统工具，请管理员安装 " + ", ".join(missing))
    cards=read("nvidia-smi","--query-gpu=driver_version,compute_cap","--format=csv,noheader,nounits")
    if not cards: raise ValueError("找不到 NVIDIA 显卡")
    drivers,sm=zip(*[(int(d.split('.')[0]),float(cap)) for d,cap in
                     (s.split(',') for s in cards.splitlines())])
    if min(drivers)<520 or (max(sm)>=10 and min(drivers)<570):
        raise ValueError("请先检查 NVIDIA 驱动兼容性，安装器不会更换驱动")
    if not os.access(ROOT,os.W_OK) or not Path("/proc/net/tcp").exists():
        raise ValueError("需要可写的个人目录和 /proc")
    return "cu128" if max(sm)>=10 else "cu118"


def uv_tool():
    for exe in [ROOT/"uv",HOME/".local/bin/uv"]:
        if exe.is_file() and read(exe,"--version").startswith("uv 0.12.9"): return exe
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for base in MIRRORS+["https://pypi.org/simple"]:
        try:
            url=base+"/uv/"
            html=opener.open(url,timeout=25).read().decode()
            href=next(x for x in re.findall('href="([^"]+)"',html) if "/"+UV+"#sha256="+UV_SHA in x)
            with tempfile.TemporaryDirectory(dir=ROOT) as td:
                wheel=Path(td)/UV
                with opener.open(urllib.parse.urljoin(url,href),timeout=120) as src, wheel.open("wb") as out:
                    shutil.copyfileobj(src,out)
                if hashlib.sha256(wheel.read_bytes()).hexdigest()!=UV_SHA: raise ValueError("uv SHA-256")
                with zipfile.ZipFile(wheel) as z:
                    name=next(x for x in z.namelist() if x.endswith("/scripts/uv"))
                    tmp=Path(td)/"uv"
                    tmp.write_bytes(z.read(name))
                    tmp.chmod(0o700)
                    tmp.replace(ROOT/"uv")
                return ROOT/"uv"
        except (OSError,StopIteration): continue
    raise RuntimeError("无法直连下载已验证的 uv")


def checkout(out):
    if out.exists(): return
    repo=LEGACY/"ComfyUI"
    if not (repo/".git").exists() or subprocess.call(
            ["git","-C",str(repo),"cat-file","-e",COMMIT+"^{commit}"],stderr=subprocess.DEVNULL):
        repo=ROOT/"comfy.git"
        if not repo.exists(): run("git","init","--bare",repo)
        run("git","-C",repo,"-c","http.proxy=","fetch","--depth=1",
            "https://github.com/Comfy-Org/ComfyUI.git",COMMIT,timeout=600)
    with tempfile.TemporaryDirectory(dir=ROOT) as td:
        tar=Path(td)/"source.tar"
        run("git","-C",repo,"archive","--format=tar","-o",tar,COMMIT)
        src=Path(td)/"src"
        src.mkdir()
        run("tar","-xf",tar,"-C",src)
        src.rename(out)


def runtime(release,cuda):
    req=(release/"scripts/requirements.lock").read_bytes()
    key=hashlib.sha256(req+cuda.encode()+COMMIT.encode()).hexdigest()[:20]
    root=ROOT/"envs"/key
    root.mkdir(parents=True,exist_ok=True)
    venv=root/"venv"
    py=venv/"bin/python"
    if not (root/"ready").exists():
        if shutil.disk_usage(ROOT).free < 18*1024**3: raise ValueError("主目录不足 18 GiB")
        note("准备独立 Python 3.12 环境")
        uv=uv_tool()
        if not py.exists():
            run(uv,"venv","--python","3.12","--managed-python",venv)
        note("安装 PyTorch、ComfyUI 依赖 · "+cuda)
        # Keep CUDA wheels on the official PyTorch index. Resolve CUDA 12 dependencies separately.
        pins=req.decode().splitlines()
        torch=[line.replace("cu118",cuda) for line in pins if line.split("==")[0] in ("torch","torchvision","torchaudio")]
        deps=[line for line in pins if not line.startswith(("torch==","torchvision==","torchaudio=="))
              and not (cuda=="cu128" and line.startswith(("nvidia-","triton==")))]
        for index in [None]+MIRRORS+["https://pypi.org/simple"]:
            try:
                run(uv,"pip","install","--python",py,"--index-url",index or MIRRORS[0],*([] if index else ["--offline"]),
                    "--index","https://download.pytorch.org/whl/"+cuda,"--index-strategy","unsafe-first-match",
                    "--only-binary",":all:",*torch,*deps,timeout=3600)
                break
            except subprocess.CalledProcessError:
                if index and index.endswith("pypi.org/simple"): raise
        run(uv,"pip","check","--python",py)
        run(py,"-I","-c","import torch, av, safetensors, transformers, yaml, requests; print(torch.__version__,torch.version.cuda)")
        (root/"ready").touch()
    link(release/"ComfyUI/.venv",venv)
    link(release/"runtimes",root/"runtimes")
    (root/"runtimes").mkdir(exist_ok=True)
    return py


def data_dir():
    if (ROOT/"data").is_dir(): return (ROOT/"data").resolve()
    # 1.4 stores the physical model location in a single YAML mapping.
    paths=LEGACY/"ComfyUI/extra_model_paths.yaml"
    if paths.is_file() and (LEGACY/"model_center/h3-lock.json").is_file():
        text=paths.read_text()
        match=re.search(r"(?m)^ +base_path: +(/[^\n]+/models)/? *$",text)
        if not match: raise ValueError("旧版数据盘路径无法识别，已保留原环境")
        data=Path(match[1]).parent
        if not (data/"models").is_dir() or not (data/"output").is_dir():
            raise ValueError("旧数据盘未挂载")
        link(ROOT/"data",data)
    else:
        (ROOT/"data").mkdir()
    return (ROOT/"data").resolve()


def prepare(release):
    cuda=preflight()
    data=data_dir()
    for key in ("input","output","user","models","temp"): (data/key).mkdir(exist_ok=True)
    if not os.access(data/"models",os.W_OK): raise ValueError("模型目录不可写")
    link(release/"data",data)
    note("准备 ComfyUI 固定版本")
    checkout(release/"ComfyUI")
    py=runtime(release,cuda)
    note("配置模型目录、扩展和工作流")
    extra=release/"ComfyUI/extra_model_paths.yaml"
    extra.write_text("data_disk_models:\n    base_path: "+json.dumps(str(data/"models"))+"\n    is_default: true\n")
    run(py,release/"model_center/setup.py")
    link(release/"ComfyUI/custom_nodes/filmstudio",release/"model_center/filmstudio")
    if not (release/"workflows").exists():
        with tempfile.TemporaryDirectory(dir=release) as td:
            run(py,release/"scripts/build_wan22.py","--output",td)
            Path(td).rename(release/"workflows")
    run(py,release/"model_center/install_diffusers.py")
    run(py,"-m","unittest","discover","-s","tests",cwd=release)
    run(py,"-m","unittest","discover","-s","tests/linux",cwd=release)
    (release/"ready").touch()


def session(name):
    return subprocess.run(["tmux","has-session","-t","="+name],stderr=subprocess.DEVNULL).returncode==0


def busy():
    if any(session("comfy_"+str(p)) for p in range(8188,8192)): return True
    db=STATE/"models/queue.db"
    if db.exists():
        with contextlib.closing(sqlite3.connect(db.as_uri()+"?mode=ro",uri=True,timeout=3)) as c:
            if c.execute("SELECT 1 FROM jobs WHERE state IN ('queued','running') LIMIT 1").fetchone(): return True
    return False


def health(release):
    try:
        reply=json.loads(read("curl","--noproxy","*","-fsS","--max-time","3","--unix-socket",SOCKET,"http://localhost/health"))
        return reply.get("service")=="FilmStudio" and reply.get("protocol")==2 and reply.get("build")==release.name
    except (ValueError,OSError,subprocess.SubprocessError): return False


def launch(release):
    run("tmux","new-session","-d","-s",PANEL,"bash",str(release/"scripts/panel.sh"),str(release),str(STATE),str(HOME))
    for _ in range(60):
        time.sleep(.4)
        if SOCKET.exists() and health(release): return
    raise RuntimeError("版本或服务健康检查失败，请查看 panel-v2.log")


def stop(release):
    if not session(PANEL): return
    pid=int(read("tmux","display-message","-p","-t",PANEL+":","#{pane_pid}"))
    cmd=Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
    if os.fsencode(release/"scripts/studio_panel.py") not in cmd:
        raise RuntimeError("面板归属不符，拒绝停止")
    run("tmux","kill-session","-t","="+PANEL)
    for _ in range(50):
        if not Path(f"/proc/{pid}").exists(): return
        time.sleep(.1)
    raise RuntimeError("面板仍在退出")


def activate(release):
    old=CURRENT.resolve() if CURRENT.is_symlink() else None
    if old==release and health(release): return True
    if old and old!=release and busy() and health(old):
        return False
    with lock(STATE/"upgrade.lock"):
        if old!=release and busy(): raise RuntimeError("工作台或下载队列占用中，空闲后请重连")
        if old:
            if old!=release: link(ROOT/"previous",old)
            stop(old)
        elif session(PANEL): raise RuntimeError("发现未纳管面板")
        try:
            link(CURRENT,release)
            launch(release)
        except BaseException:
            try:
                stop(release)
            finally:
                if old: link(CURRENT,old)
                else: CURRENT.unlink(missing_ok=True)
            if old: launch(old)
            raise
    return True


def parse_version(text):
    match=re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?",text.strip())
    if not match: raise ValueError("版本号格式异常: "+text.strip())
    return (int(match[1]),int(match[2]),int(match[3]),0 if match[4] else 1,match[4] or "")


def main():
    os.umask(0o077)
    for k in list(os.environ):
        if k.lower().endswith("_proxy") or k.startswith(("PIP_","UV_INDEX","UV_DEFAULT_INDEX")): os.environ.pop(k,None)
    os.environ.update(NO_PROXY="*",no_proxy="*",CUDA_VISIBLE_DEVICES="",UV_NO_CONFIG="1",GIT_TERMINAL_PROMPT="0")
    ROOT.mkdir(parents=True,exist_ok=True)
    STATE.mkdir(parents=True,exist_ok=True)
    with lock(ROOT/"deploy.lock"):
        release=SOURCE
        if sys.argv[1:]==["--rollback"]: release=(ROOT/"previous").resolve(strict=True)
        if release.parent!=ROOT/"releases": raise ValueError("无效版本目录")
        if CURRENT.is_symlink() and CURRENT.resolve()!=release and sys.argv[1:]!=["--rollback"]:
            version=lambda r: parse_version((r/"VERSION").read_text())
            if version(CURRENT)>version(release): raise ValueError("服务器版本较新，请更新 Mac 客户端")
        if not (release/"ready").exists(): prepare(release)
        if CURRENT.resolve()!=release: note("等待工作台空闲并切换服务端")
        (STATE/"models").mkdir(exist_ok=True)
        cache=STATE/"models/.wan22-verified.json"
        old=LEGACY/"model_center/.wan22-verified.json"
        if old.is_file() and not cache.exists(): shutil.copy2(old,cache)
        if activate(release):
            note("FilmStudio ready "+release.name)
        else:
            note("FilmStudio deferred "+CURRENT.resolve().name)


if __name__=="__main__":
    try:
        main()
    except Exception as exc:
        import traceback
        traceback.print_exc()
        print("部署未完成 ·",str(exc)[:420],file=sys.stderr)
        sys.exit(1)
