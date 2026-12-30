"""FilmStudio model catalog, invoked via SSH stdin. No listening port and no GPU use."""
import fcntl
import hashlib
import json
import os
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from itertools import islice
from pathlib import Path

import requests

from catalog import EXT, KINDS, SOURCES, describe, fetch, fingerprint, lookup, parse, requirements, safe_path

os.umask(0o077)
BASE = Path(__file__).resolve().parent.parent
ROOT = (BASE/"data").resolve()/"models"
OTHER = BASE/"ComfyUI/models"
STATE = Path.home()/".local/state/comfy-studio/models"
STAGE = ROOT.parent/".filmstudio-downloads"
WORKFLOWS = BASE/"workflows"
GIB = 1024**3


def database():
    STATE.mkdir(mode=0o700,parents=True,exist_ok=True)
    db=sqlite3.connect(STATE/"queue.db",timeout=15)
    db.row_factory=sqlite3.Row
    db.executescript("""
        CREATE TABLE IF NOT EXISTS catalog (id TEXT PRIMARY KEY, meta TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY, meta TEXT NOT NULL,
            state TEXT NOT NULL, message TEXT NOT NULL DEFAULT '', created REAL NOT NULL);
    """)
    return db


def cache(db,files):
    with db:
        db.executemany("INSERT OR REPLACE INTO catalog VALUES (?,?)",
                       [(f["id"],json.dumps(f)) for f in files])
    return [{k:v for k,v in f.items() if k!="url"} for f in files]


def identity(st):
    return [st.st_dev,st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns]


def verification_path():
    return STATE/".wan22-verified.json"


def verify_weight(path,spec):
    before=path.lstat()
    if not stat.S_ISREG(before.st_mode) or before.st_size!=spec["size"]:
        raise ValueError(f"非普通文件或大小不符，实测 {before.st_size}，预期 {spec['size']}")
    version=identity(before)
    # Recent writes can share one Linux filesystem timestamp tick. Let it
    # pass before reading, so a later in-place write invalidates the record.
    if time.time_ns()-before.st_ctime_ns < 20_000_000:
        time.sleep(0.02)
    digest=hashlib.sha256()
    with path.open("rb") as stream:
        if identity(os.fstat(stream.fileno()))!=version:
            raise ValueError("打开文件时版本已改变")
        while chunk:=stream.read(4*1024**2):
            digest.update(chunk)
        if identity(os.fstat(stream.fileno()))!=version or identity(path.lstat())!=version:
            raise ValueError("校验期间文件已改变")
    actual=digest.hexdigest()
    if actual!=spec["sha256"]:
        raise ValueError(f"SHA-256 不匹配，实测 {actual}，预期 {spec['sha256']}")
    return dict(version=version,sha=actual)


def verify_wan():
    files=json.loads((BASE/"scripts/wan22-lock.json").read_text())["files"]
    records={}
    for key,spec in files.items():
        try:
            if not safe_path(key):
                raise ValueError("无效权重路径")
            record=verify_weight(ROOT/key,spec)
        except (OSError,ValueError) as exc:
            record=dict(error=str(exc))
        records[key]=record
        print(key,record,flush=True)
    dest=verification_path()
    with tempfile.NamedTemporaryFile(dir=dest.parent,mode="w",delete=False) as tmp:
        json.dump(records,tmp,ensure_ascii=False,indent=2)
    try:
        os.replace(tmp.name,dest)
    finally:
        Path(tmp.name).unlink(missing_ok=True)
    return all("sha" in record for record in records.values())


def installed_sha(path,st,job,spec,record):
    if path.is_symlink():
        return ""
    if spec and record is not None:
        if (isinstance(record,dict) and record.get("version")==identity(st)
                and st.st_size==spec["size"] and record.get("sha")==spec["sha256"]):
            return record["sha"]
        # Only a newer, independently verified queue installation can supersede the cache.
        if "file_id" not in job or job.get("sha")!=spec["sha256"]:
            return ""
    if st.st_size!=job.get("size") or st.st_mtime_ns!=job.get("mtime"):
        return ""
    if "file_id" in job and job["file_id"]!=[st.st_dev,st.st_ino]:
        return ""
    return job.get("sha","")


def installed(db):
    known={}
    for row in db.execute("SELECT meta FROM jobs WHERE state='done'"):
        f=json.loads(row[0]);known[(f["kind"],f["name"])]=f
    lock=BASE/"scripts/wan22-lock.json"
    verified={}
    pinned={}
    if lock.is_file():
        data=json.loads(lock.read_text())
        pinned=data["files"]
        for key,spec in pinned.items():
            known.setdefault(tuple(key.split("/",1)),dict(repo=data["repo"],size=spec["size"]))
        try:
            records=json.loads(verification_path().read_text())
            if isinstance(records,dict):
                verified=records
        except (OSError,ValueError):
            pass
    result=[]
    seen=set()
    for kind in KINDS:
        folders=[ROOT/kind,OTHER/kind]
        if kind=="interpolation_models":
            folders.append(OTHER/"frame_interpolation")
        for folder in folders:
            if not folder.is_dir():continue
            for p in folder.rglob("*"):
                if not p.name.lower().endswith(EXT+(".ckpt",".pth",".pt",".bin")) or not p.is_file():
                    continue
                try:
                    rel=p.relative_to(folder).as_posix()
                    st=p.stat()
                except FileNotFoundError:
                    continue
                entry=(kind,rel,st.st_dev,st.st_ino)
                if entry in seen:continue
                seen.add(entry)
                f=known.get((kind,rel),{})
                key=kind+"/"+rel
                sha=installed_sha(p,st,f,pinned.get(key),verified.get(key)) if folder==ROOT/kind else ""
                result.append(dict(id=str(p),name=rel,kind=kind,size=st.st_size,
                                   repo=f.get("repo",""),sha=sha,
                                   detail=describe(rel+" "+f.get("repo",""))))
    return result


def parts(id):
    return STAGE/(id+".part")


def destination(f,create=False):
    if f["kind"] not in KINDS or not safe_path(f["name"]) or not f["name"].lower().endswith(EXT):
        raise ValueError("请选择正确分类和安全的文件名")
    path=ROOT/f["kind"]/f["name"]
    parent=ROOT
    for part in path.relative_to(ROOT).parts[:-1]:
        parent=parent/part
        if parent.is_symlink():raise ValueError("目标目录含符号链接")
        if create:parent.mkdir(mode=0o700,exist_ok=True)
    if path.is_symlink():raise ValueError("文件名已被占用")
    return path


def check_space(n):
    if shutil.disk_usage(ROOT).free < n+10*GIB:
        raise ValueError("数据盘空间不足，需为服务器保留 10 GiB")


def enqueue(db,selections):
    if not isinstance(selections,list) or not 1<=len(selections)<=100:
        raise ValueError("一次请选择 1–100 个组件")
    db.execute("BEGIN IMMEDIATE")
    existing=installed(db)
    busy=set()
    reserved=0
    for row in db.execute("SELECT * FROM jobs WHERE state!='done'"):
        f=json.loads(row["meta"])
        busy.add((f["kind"],f["name"]))
        busy.add(f["sha"])
        tmp=parts(row["id"])
        if row["state"] in ("queued","running"):
            reserved+=max(0,f["size"]-(tmp.stat().st_size if tmp.exists() else 0))
    for item in selections:
        row=db.execute("SELECT meta FROM catalog WHERE id=?",(item["id"],)).fetchone()
        if not row:raise ValueError("请重新检索文件")
        f=json.loads(row[0])
        f["kind"]=item["kind"]
        sub=item.get("name",f["name"])
        if not safe_path(sub) or Path(sub).name!=f["name"]:raise ValueError("文件名与仓库不一致")
        f["name"]=sub
        target=destination(f)
        key=(f["kind"],sub)
        if key in busy or f["sha"] in busy:raise ValueError("下载管理中已有此任务，请继续或重试")
        if any((r["kind"],r["name"])==key or f["sha"]==r["sha"] for r in existing):
            raise ValueError("该文件已经存在，将复用现有权重。请刷新列表。")
        if target.exists() or target.with_suffix(".partial").exists():
            raise ValueError("同名文件存在或正被其他任务下载")
        reserved+=f["size"]
        busy.update([key,f["sha"]])
        db.execute("INSERT OR REPLACE INTO jobs VALUES (?,?, 'queued','',?)",(f["sha"],json.dumps(f),time.time()))
    check_space(reserved)
    db.commit()


def active(db,id):
    row=db.execute("SELECT state FROM jobs WHERE id=?",(id,)).fetchone()
    if not row or row[0]!="running":raise InterruptedError()


def domestic_source(f):
    if f["source"] != "Hugging Face":
        return f
    try:
        repo=f["repo"]
        if f["sha"]=="4f57821f5837f32f7142b67d815606dbd7550f194e5c769f7d6c3f83b146a5e6":
            repo="LBH-123-AI/Minimax_h3_Latent_Upscaler"
        _, candidates=lookup("ModelScope", repo)
        for item in candidates:
            if (item["size"],item["sha"]) == (f["size"],f["sha"]):
                return {**f,"url":item["url"],"source":"ModelScope","repo":repo}
    except (ValueError, requests.RequestException):
        pass
    return f  # catalog.fetch routes Hugging Face through hf-mirror, without proxies.


def direct_ranges(db,f,tmp,pos):
    """Commit contiguous ranges only. On interruption the prefix remains resumable."""
    size=f["size"]
    block=16*1024**2
    def read_block(start):
        end=min(start+block,size)-1
        headers={"Accept-Encoding":"identity","Range":f"bytes={start}-{end}"}
        with fetch(f["url"],stream=True,headers=headers) as r:
            if r.status_code!=206 or r.headers.get("Content-Range")!=f"bytes {start}-{end}/{size}":
                raise ValueError("镜像未返回匹配的分段")
            data=r.raw.read(end-start+1)
            if len(data)!=end-start+1:
                raise requests.RequestException("short range")
            return data
    starts=iter(range(pos,size,block))
    with ThreadPoolExecutor(max_workers=4) as pool, tmp.open("ab") as out:
        pending=[pool.submit(read_block,start) for start in islice(starts,4)]
        while pending:
            chunk=pending.pop(0).result()
            active(db,f["sha"])
            out.write(chunk)
            start=next(starts,None)
            if start is not None:pending.append(pool.submit(read_block,start))
        out.flush()
        os.fsync(out.fileno())


def recv(db,f,tmp):
    # Only append to a matching HTTP byte range. Final SHA-256 is mandatory.
    id=f["sha"]
    if tmp.is_symlink():raise ValueError("临时路径不可用")
    pos=tmp.stat().st_size if tmp.exists() else 0
    if pos==f["size"]:return
    check_space(f["size"]-pos)
    if f["source"]=="ModelScope" and f["size"]>64*1024**2:
        try:
            return direct_ranges(db,f,tmp,pos)
        except ValueError:
            active(db,id)
            pos=tmp.stat().st_size if tmp.exists() else 0
    headers={"Accept-Encoding":"identity"}
    if pos:headers["Range"]=f"bytes={pos}-"
    with fetch(f["url"],stream=True,headers=headers) as r:
        if r.status_code==206:
            cr=r.headers.get("Content-Range","")
            if cr!=f'bytes {pos}-{f["size"]-1}/{f["size"]}':
                raise ValueError("分段范围与文件版本不匹配")
        elif r.status_code==200:
            pos=0
        else:raise ValueError("下载响应无效")
        n=int(r.headers.get("Content-Length",0))
        if n and n+pos!=f["size"]:raise ValueError("仓库返回的大小不符，请重新检索")
        with tmp.open("ab" if pos else "wb") as out:
            for chunk in r.iter_content(1024**2):
                active(db,id)
                if pos+len(chunk)>f["size"]:raise ValueError("下载大小超出清单")
                out.write(chunk)
                pos+=len(chunk)
            out.flush()
            os.fsync(out.fileno())
    if pos!=f["size"]:raise requests.RequestException("incomplete")


def refresh_instances(kind):
    # Ask only our running ComfyUI servers to rescan their filename cache.
    if kind=="interpolation_models":
        kind="frame_interpolation"
    try:
        panes=subprocess.run(["tmux","list-sessions","-F","#{session_name}"],capture_output=True,
                             timeout=3,text=True).stdout.splitlines()
        with requests.Session() as session:
            session.trust_env=False
            for port in range(8188,8192):
                if f"comfy_{port}" in panes:
                    try:
                        session.get(f"http://127.0.0.1:{port}/models/{kind}",timeout=3,allow_redirects=False)
                    except requests.RequestException:pass
    except (OSError,subprocess.TimeoutExpired):pass


def install(db,f):
    id=f["sha"]
    tmp=parts(id)
    target=destination(f,True)
    if target.with_suffix(".partial").exists():raise ValueError("另一个下载器正在写入该文件")
    f=domestic_source(f)
    for attempt in range(4):
        active(db,id)
        try:
            recv(db,f,tmp)
            break
        except requests.RequestException:
            if attempt==3:raise ValueError("网络中断，已保留断点")
            time.sleep(2**attempt)
    with db:
        db.execute("UPDATE jobs SET message='正在核对 SHA-256' WHERE id=? AND state='running'",(id,))
    active(db,id)
    with tmp.open("rb") as stream:
        h=hashlib.file_digest(stream,"sha256").hexdigest()
    if h!=id:
        tmp.unlink()
        raise ValueError("SHA-256 不匹配，已丢弃损坏的临时文件")
    if f["name"].lower().endswith(".safetensors"):
        from safetensors import safe_open
        with safe_open(str(tmp),framework="np") as model:
            if not model.keys():raise ValueError("权重没有张量")
    else:
        with tmp.open("rb") as fp:
            if fp.read(4)!=b"GGUF":raise ValueError("GGUF 文件头无效")
    db.execute("BEGIN IMMEDIATE")
    active(db,id)
    if target.exists() and not target.samefile(tmp):
        raise ValueError("目标路径已有文件，未覆盖")
    if not target.exists():os.link(tmp,target)
    st=target.stat()
    f["mtime"]=st.st_mtime_ns
    f["file_id"]=[st.st_dev,st.st_ino]
    db.execute("UPDATE jobs SET meta=?,state='done', message='校验完成' WHERE id=?",(json.dumps(f),id))
    db.commit()
    tmp.unlink(missing_ok=True)
    refresh_instances(f["kind"])


def worker(db):
    with (STATE/"worker.lock").open("a") as lock:
        try:fcntl.flock(lock,fcntl.LOCK_NB | fcntl.LOCK_EX)
        except BlockingIOError:return
        STAGE.mkdir(mode=0o700,exist_ok=True)
        if STAGE.is_symlink():raise ValueError("暂存目录异常")
        with db:db.execute("UPDATE jobs SET state='queued' WHERE state='running'")
        while True:
            db.execute("BEGIN IMMEDIATE")
            row=db.execute("SELECT * FROM jobs WHERE state='queued' ORDER BY created LIMIT 1").fetchone()
            if not row:
                db.commit()
                break
            db.execute("UPDATE jobs SET state='running',message='' WHERE id=?",(row["id"],))
            db.commit()
            try:install(db,json.loads(row["meta"]))
            except InterruptedError:db.rollback()
            except Exception as exc:
                db.rollback()
                msg=str(exc)[:200] if isinstance(exc,(ValueError,OSError)) else type(exc).__name__
                with db:db.execute("UPDATE jobs SET state='failed',message=? WHERE id=? AND state='running'",(msg,row["id"]))


def launch():
    with (STATE/"worker.lock").open("a") as lock:
        try:fcntl.flock(lock,fcntl.LOCK_NB | fcntl.LOCK_EX)
        except BlockingIOError:return
    subprocess.Popen([sys.executable,str(Path(__file__).resolve()),"worker"],start_new_session=True,
                     stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,close_fds=True)


def status(db):
    jobs=[]
    for row in db.execute("SELECT * FROM jobs ORDER BY created DESC"):
        f=json.loads(row["meta"])
        tmp=parts(row["id"])
        try:n=tmp.stat().st_size
        except FileNotFoundError:n=0
        if row["state"]=="done":n=f["size"]
        jobs.append(dict(id=row["id"],name=f["name"],kind=f["kind"],source=f["source"],
                         size=f["size"],received=n,state=row["state"],message=row["message"]))
    if any(j["state"] in ("running","queued") for j in jobs):launch()
    flows=[p.name for p in WORKFLOWS.glob("*.json") if p.is_file() and not p.is_symlink()]
    return dict(models=installed(db),kinds=KINDS,jobs=jobs,workflows=sorted(flows),
                free=shutil.disk_usage(ROOT).free)


def inspect_flow(db,request):
    if "workflow" in request:
        graph=request["workflow"]
    else:
        name=request["filename"]
        p=WORKFLOWS/name
        if name!=Path(name).name or not name.endswith(".json") or p.is_symlink():
            raise ValueError("工作流路径无效")
        graph=json.loads(p.read_text())
    items=requirements(graph)
    have=installed(db)
    lock=BASE/"scripts/wan22-lock.json"
    pinned=json.loads(lock.read_text()) if lock.exists() else {}
    additions=[]
    catalog={}
    for row in db.execute("SELECT meta FROM catalog"):
        info=json.loads(row[0])
        catalog.setdefault(info["name"],{})[info["sha"]]=info
    def match(item):
        name=item["name"]
        kind=item["kind"]
        item["installed"]=any(m["name"]==name and (not kind or m["kind"]==kind) for m in have)
        item["choice"]=None
        url=item.pop("url")
        if item["installed"]:return
        spec=pinned.get("files",{}).get(kind+"/"+name)
        if spec:
            f=dict(id=fingerprint("wan"+spec["sha256"]),name=Path(name).name,kind=kind,
                   repo=pinned["repo"],size=spec["size"],sha=spec["sha256"],path=name,
                   url="https://huggingface.co/{repo}/resolve/{revision}/split_files/".format(**pinned)+name,
                   detail=describe(name),source=SOURCES[0])
        elif url:
            try:
                s,q,rev,path=parse(SOURCES[0],url)
                if not path and s!="Civitai":return
                candidates=lookup(s,url)[1]
                files=[c for c in candidates if c["name"]==Path(name).name]
                if len(files)!=1:return
                f=files[0]
                if f["kind"] and kind and kind!=f["kind"]:return
            except Exception:return
        else:
            cached=list(catalog.get(Path(name).name,{}).values())
            if len(cached)!=1 or cached[0]["kind"]!=kind:return
            f=cached[0]
        if not kind and not f["kind"]:return
        item["kind"]=kind or f["kind"]
        item["choice"]={k:v for k,v in f.items() if k!="url"}
        additions.append(f)
    with ThreadPoolExecutor(max_workers=4) as pool:list(pool.map(match,items))
    cache(db,additions)
    return dict(needs=items)


def main(req,db):
    op=req["op"]
    if op in ("profiles","prepare"):
        import studio
        files=studio.catalog()
        if op=="profiles":cache(db,list(files.values()))
        return studio.handle(req,files,installed(db))
    if op=="search":
        repos,files=lookup(req["source"],req["query"])
        return dict(repos=repos,files=cache(db,files))
    if op=="workflow":return inspect_flow(db,req)
    if op=="enqueue":
        enqueue(db,req["items"])
    elif op in ("pause","resume","cancel"):
        id=req["id"]
        if not re.fullmatch("[0-9a-f]{64}",id):raise ValueError("任务无效")
        with db:
            if op=="pause":
                db.execute("UPDATE jobs SET state='paused', message='' WHERE id=? AND state IN ('running','queued')",(id,))
            if op=="resume":
                db.execute("UPDATE jobs SET state='queued',message='' WHERE id=? AND state IN ('paused','failed')",(id,))
            if op=="cancel":
                with (STATE/"worker.lock").open("a") as lock:
                    try:fcntl.flock(lock,fcntl.LOCK_NB | fcntl.LOCK_EX)
                    except BlockingIOError:raise ValueError("正在写入，请暂停并等待当前传输结束后移除")
                    n=db.execute("DELETE FROM jobs WHERE id=? AND state IN ('paused','failed')",(id,)).rowcount
                    if n:parts(id).unlink(missing_ok=True)
    elif op!="status":raise ValueError("请求不支持")
    return status(db)


if __name__=="__main__":
    if sys.argv[1:]==["verify-wan"]:
        sys.exit(0 if verify_wan() else 1)
    STATE.mkdir(parents=True,exist_ok=True)
    guard=(STATE.parent/"upgrade.lock").open("a")
    fcntl.flock(guard,fcntl.LOCK_SH)
    db=database()
    if sys.argv[1:]==["worker"]:
        worker(db)
    else:
        try:
            raw=sys.stdin.buffer.read(8*1024*1024+1)
            if len(raw)>8*1024*1024:raise ValueError("JSON 超过 8 MiB")
            print(json.dumps(main(json.loads(raw),db),ensure_ascii=False))
        except Exception as exc:
            msg=str(exc)[:240] if isinstance(exc,(ValueError,FileNotFoundError)) else type(exc).__name__
            print(json.dumps({"error":msg}))
