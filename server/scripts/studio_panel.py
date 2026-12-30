#!/usr/bin/env python3
import http.server
import signal, fcntl, secrets, traceback
from exports import Exports
from hardware import assess
import json
import mimetypes
import os
import subprocess
import urllib.parse
import urllib.request
from pathlib import Path

import socketserver, socket, threading, time, shlex
STATE = Path.home()/".local/state/comfy-studio"
STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
LOCK = threading.RLock()
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
BASE = Path(__file__).resolve().parents[1]
COMFY_DIR = BASE/"ComfyUI"
DATA_DIR = (BASE/"data").resolve()
VENV_PY = COMFY_DIR / ".venv/bin/python"
ALLOWED_PORTS = [8188, 8189, 8190, 8191]
def topology():
    import re
    try:
        raw = subprocess.check_output(["nvidia-smi","topo","-m"],text=True,timeout=4,stderr=subprocess.DEVNULL)
    except (OSError,subprocess.SubprocessError):
        return {}
    pairs={}
    for row in raw.splitlines():
        cols=row.split()
        if not cols or not re.fullmatch(r"GPU[0-9]+",cols[0]): continue
        a=int(cols[0][3:])
        peers=[i for i,value in enumerate(cols[1:]) if re.fullmatch(r"NV[0-9]+",value)]
        if len(peers)==1:
            pairs[a]="NVLink "+"↔".join(map(str,sorted([a,peers[0]])))
    return pairs


NVLINK_PAIRS = topology() if __name__=="__main__" else {}
def run_cmd(cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=6)


def availability(used, total, util, compute):
    # Background display allocations are safe to consider only if no CUDA
    # workload is listed. Never use low utilization alone as an ownership test.
    if compute is None:
        return False, "进程状态未知"
    if compute:
        return False, "计算进程"
    if util != 0:
        return False, "计算中"
    if used > 4096 or total <= used or used < 0:
        return False, "显存占用"
    return True, ""


def get_gpus():
    res = run_cmd([
        "nvidia-smi",
        "--query-gpu=index,name,memory.used,memory.total,utilization.gpu,temperature.gpu,uuid,compute_cap",
        "--format=csv,noheader,nounits",
    ])
    gpus = []
    if res.returncode != 0:
        return gpus
    apps = run_cmd(["nvidia-smi","--query-compute-apps=gpu_uuid","--format=csv,noheader,nounits"])
    active = {v.strip() for v in apps.stdout.splitlines() if v.strip()}
    known = apps.returncode==0 and all(v.startswith("GPU-") for v in active)
    for line in res.stdout.strip().splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) < 7:
            continue
        idx = int(parts[0])
        if not all(x.isdigit() for x in parts[2:4]): continue
        used, total = int(parts[2]), int(parts[3])
        idle,reason=availability(used,total,int(parts[4]) if parts[4].isdigit() else -1,parts[6] in active if known else None)
        gpus.append({
            "index": idx,
            "name": parts[1],
            "capability": float(parts[7]) if len(parts)>7 and parts[7].replace(".","",1).isdigit() else None,
            "used_mb": used,
            "total_mb": total,
            "util": int(parts[4]) if parts[4].isdigit() else -1,
            "temp": int(parts[5]) if parts[5].isdigit() else -1,
            "nvlink": NVLINK_PAIRS.get(idx, "PCIe"),
            "idle": idle, "reason": reason,
        })
    return gpus


def queue(port):
    with HTTP.open(f"http://127.0.0.1:{port}/api/queue", timeout=1) as r:
        q = json.load(r)
    if not all(isinstance(q[k], list) for k in ("queue_running", "queue_pending")):
        raise ValueError("队列响应异常")
    return len(q["queue_running"]) + len(q["queue_pending"])


def pane(p):
    result = run_cmd(["tmux", "list-panes", "-a", "-F",
                      "#{session_name} #{session_id} #{pane_pid}"])
    return [line.split()[1:] for line in result.stdout.splitlines()
            if line.startswith(f"comfy_{p} ")]


def owns_listener(pid, port):
    root = Path("/proc") / str(pid)
    with open("/proc/net/tcp") as tcp:
        inodes = {line.split()[9] for line in tcp if line.split()[1] == f"0100007F:{port:04X}"
                  and line.split()[3] == "0A"}
    for fd in (root / "fd").iterdir():
        try:
            if os.readlink(fd) in {f"socket:[{i}]" for i in inodes}:
                return True
        except FileNotFoundError:
            pass
    return False


def instance(p):
    meta = STATE/f"{p}.json"
    panes = pane(p)
    record = json.loads(meta.read_text()) if meta.exists() else {}
    cards = record.get("gpus", [])
    count, sid = None, None
    status = "已停止"
    if panes:
        status = "未纳管"
        if len(panes) == 1 and cards:
            session, pid = panes[0]
            try:
                env = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
                if ("STUDIO_JOB="+record["token"]).encode() in env:
                    sid = session
                    status = "启动中" if time.time()-meta.stat().st_mtime < 180 else "无响应"
                    if owns_listener(pid, p):
                        count = queue(p)
                        status = "就绪"
            except (OSError, ValueError, KeyError, http.client.HTTPException):
                pass
    elif cards:
        status = "启动失败或异常退出"
    else:
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                probe.bind(("127.0.0.1", p))
            except OSError:
                status = "端口被占用"
    return dict(port=p, status=status, gpus=cards, count=count, live=bool(panes), sid=sid)


def snapshot():
    with LOCK:
        items = [instance(p) for p in ALLOWED_PORTS]
        reserved = {g for i in items if i["live"] for g in i["gpus"]}
        cards = get_gpus()
        for g in cards:
            g["assigned"] = g["index"] in reserved
            g["idle"] = g["idle"] and not g["assigned"]
        return dict(instances=items, gpus=cards, boot=Path("/proc/sys/kernel/random/boot_id").read_text().strip())


def control(action, p, cards, preset=None, native=False):
    with LOCK, (STATE/"upgrade.lock").open("a") as guard:
        fcntl.flock(guard,fcntl.LOCK_SH|fcntl.LOCK_NB)
        info = instance(p)
        session = f"comfy_{p}"
        meta = STATE/f"{p}.json"
        if action == "/api/start":
            devices = {g["index"]:g for g in snapshot()["gpus"] if g["idle"]}
            free = {i:g["total_mb"]-g["used_mb"] for i,g in devices.items()}
            if (info["live"] or not isinstance(cards, list) or not cards
                or any(type(g) is not int or g not in free for g in cards)
                or len(set(cards)) != len(cards)):
                return False, "请重新选择空闲卡和未运行的实例"
            with socket.socket() as probe:
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                probe.bind(("127.0.0.1", p))
            if preset:
                policy=assess([devices[i] for i in sorted(cards)],preset,native)
                if policy["native"]!=native:
                    return False,"显存或设备能力已变化，请重新选择原生模式"
            args = [str(VENV_PY), "main.py", "--listen", "127.0.0.1",
                    "--port", str(p), "--disable-pinned-memory", "--disable-dynamic-vram",
                    "--disable-cuda-malloc", "--disable-async-offload", "--reserve-vram", "1.5",
                    "--input-directory", str(DATA_DIR/"input")]
            for key in ("temp", "user", "output"):
                folder = DATA_DIR/key/str(p)
                folder.mkdir(exist_ok=True, parents=True)
                args.extend([f"--{key}-directory", str(folder)])
            if min(free[g] for g in cards)<16*1024:
                args.append("--lowvram")
            ids = ",".join(map(str, sorted(cards)))
            token = secrets.token_hex(16)
            log = STATE / f"{p}.log"
            if log.exists():
                log.rename(STATE / f"{p}.{time.time_ns()}.log")
            cmd = (f'umask 077; export HOME={shlex.quote(str(Path.home()))} STUDIO_JOB={token} PYTHONUNBUFFERED=1; exec >{shlex.quote(str(log))} 2>&1; cd {shlex.quote(str(COMFY_DIR))} || exit 1; '
                   'export PATH="$HOME/.local/bin:$PATH" CUDA_DEVICE_ORDER=PCI_BUS_ID OMP_NUM_THREADS=4 PYTORCH_CUDA_ALLOC_CONF=backend:native; '
                   'unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; '
                   'export no_proxy="*" NO_PROXY="*" HF_ENDPOINT=https://hf-mirror.com HF_HUB_DISABLE_XET=1; '
                   'export NCCL_SOCKET_IFNAME=lo; '
                   f'export HF_HOME={shlex.quote(str(DATA_DIR/"hf_cache"))} CUDA_VISIBLE_DEVICES={ids}; '
                   'exec ' + shlex.join(args))
            temp = meta.with_suffix(".tmp")
            temp.write_text(json.dumps(dict(gpus=sorted(cards), token=token)))
            temp.replace(meta)
            r = run_cmd(["tmux","new-session","-d","-s",session,"bash","-c",cmd])
            if r.returncode:
                meta.unlink(missing_ok=True)
                return False, r.stderr
            return True, "已提交启动，请等待队列接口就绪"
        if info["count"] != 0:
            return False, "有排队或运行中的任务，或队列不可查，暂不操作"
        if action == "/api/unload":
            req = urllib.request.Request(f"http://127.0.0.1:{p}/api/free",
                data=b'{"unload_models":true,"free_memory":true}',
                headers={"Content-Type":"application/json"})
            with HTTP.open(req, timeout=5):
                return True, "已申请释放显存，请观察实际显存"
        if action == "/api/stop":
            r = run_cmd(["tmux","kill-session","-t",info["sid"]])
            if r.returncode:
                return False, r.stderr
            meta.unlink(missing_ok=True)
            return True, "已请求停止，请核对进程和显存"
        return False, "未知操作"


def quiet():
    with LOCK:
        items = [instance(p) for p in ALLOWED_PORTS]
        return {str(i["port"]): i["count"] == 0 or i["status"] == "已停止" for i in items}


EXPORTS = Exports(DATA_DIR/"output", quiet)


def scanner():
    while True:
        time.sleep(10)
        try:
            EXPORTS.scan()
        except Exception:
            traceback.print_exc()


HTML = r"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>电影工坊总控台</title>
<style>
body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#0f1117;color:#e6edf3;max-width:1060px;margin:24px auto;padding:0 16px}
h1{font-size:22px;margin-bottom:4px} .sub{color:#8b949e;font-size:13px;margin-bottom:18px}
.card{background:#161b22;border:1px solid #30363d;border-radius:10px;padding:16px;margin-bottom:16px}
.grid{display:grid;grid-template-columns:repeat(4,1fr);gap:10px}
.gpu{border:1px solid #30363d;border-radius:8px;padding:10px;cursor:pointer;background:#0d1117}
.gpu.sel{border-color:#58a6ff;background:#13233a}
.badge{font-size:11px;padding:2px 6px;border-radius:10px;margin-left:4px}
.idle{background:#1f4d2e;color:#7ee787} .busy{background:#5a1e23;color:#ff7b72} .nv{background:#2d2654;color:#d2a8ff}
button{background:#238636;color:#fff;border:none;border-radius:6px;padding:8px 14px;cursor:pointer;font-size:13px;margin-right:6px}
button.sec{background:#30363d} button.warn{background:#9e6a03} button.danger{background:#da3633}
.row{display:flex;align-items:center;justify-content:space-between;padding:8px 0;border-bottom:1px solid #21262d}
a{color:#58a6ff;text-decoration:none} .msg{padding:8px 12px;border-radius:6px;background:#1c2128;margin-bottom:12px;font-size:13px}
</style></head><body>
<h1>🎬 电影工坊总控台</h1>
<div class="sub">0 显存常驻控制面 ｜ 选卡 · 启停 · 释放显存 · 预览下载</div>
<div id="msg" class="msg" style="display:none"></div>

<div class="card">
  <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
    <b>① 选择显卡（点击卡片勾选）</b>
    <div>
      <button class="sec" onclick="pickPreset('one')">1 张空闲卡</button>
      <button class="sec" onclick="pickPreset('nvlink')">空闲 NVLink 双卡</button>
      <button class="sec" onclick="pickPreset('all')">全部空闲卡</button>
      <button class="sec" onclick="clearSel()">清空勾选</button>
    </div>
  </div>
  <div id="gpus" class="grid"></div>
  <div style="margin-top:12px;display:flex;align-items:center;gap:10px">
    <span>目标端口:</span>
    <select id="port" style="background:#0d1117;color:#fff;padding:6px;border-radius:6px;border:1px solid #30363d">
      <option value="8188">8188 (主工作台)</option>
      <option value="8189">8189 (并发分镜 2)</option>
      <option value="8190">8190 (并发分镜 3)</option>
      <option value="8191">8191 (并发分镜 4)</option>
    </select>
    <button onclick="startComfy()">🚀 用所选显卡启动 ComfyUI</button>
  </div>
</div>

<div class="card">
  <b>② 运行中的 ComfyUI 实例（自主释放显存 / 关停）</b>
  <div id="instances" style="margin-top:8px"></div>
</div>

<div class="card">
  <div style="display:flex;justify-content:space-between;align-items:center">
    <b>③ 最新生成成片</b>
    <button class="sec" onclick="loadOutputs()">刷新列表</button>
  </div>
  <div id="outputs" style="margin-top:8px;max-height:260px;overflow:auto;font-size:13px"></div>
</div>

<script>
let selected = new Set();
let lastGpus = [];
const showMsg = (t) => { const m=document.getElementById('msg'); m.style.display='block'; m.textContent=t; };

async function refresh() {
  const res = await fetch('/api/status'); const data = await res.json();
  lastGpus = data.gpus;
  selected = new Set([...selected].filter(n=>lastGpus.some(g=>g.index===n && g.idle)));
  document.getElementById('gpus').innerHTML = data.gpus.map(g => `
    <div class="gpu ${selected.has(g.index)?'sel':''}" onclick="${g.idle ? `toggleGpu(${g.index})` : ''}">
      <div><b>GPU ${g.index}</b>
        <span class="badge ${g.idle?'idle':'busy'}">${g.idle?'空闲':'占用中'}</span>
        ${g.nvlink.startsWith('NVLink')?`<span class="badge nv">${g.nvlink}</span>`:''}
      </div>
      <div style="font-size:12px;color:#8b949e;margin-top:6px">
        显存: ${(g.used_mb/1024).toFixed(1)} / ${(g.total_mb/1024).toFixed(0)} GB<br>
        利用率: ${g.util}% ｜ 温度: ${g.temp}°C
      </div>
    </div>`).join('');

  document.getElementById('instances').innerHTML = data.instances.map(i => `
    <div class="row">
      <div>服务端 ${i.port} · ${i.status} · GPU ${i.gpus.join(',') || '—'} · 任务 ${i.count ?? '—'}</div>
      <div><a target="_blank" href="/log/${i.port}">日志</a>
      ${i.status==='就绪' ? `<a target="_blank" href="http://127.0.0.1:${10000+i.port}">打开 ComfyUI</a>` : ''}
      ${i.count===0 ? `<button onclick="act('/api/unload',{port:${i.port}})">释放显存</button>
      <button class="danger" onclick="if(confirm('已保存画布并停止提交新任务？')) act('/api/stop',{port:${i.port}})">停止</button>` : ''}
      </div></div>`).join('');
}


function toggleGpu(i){ selected.has(i)?selected.delete(i):selected.add(i); refresh(); }
function clearSel(){ selected.clear(); refresh(); }
function pickPreset(mode){
  selected.clear();
  const idle = lastGpus.filter(g => g.idle).sort((a,b)=>a.used_mb-b.used_mb).map(g => g.index);
  if(mode==='one' && idle.length) selected.add(idle[0]);
  if(mode==='nvlink'){
    for(const g of lastGpus.filter(g=>g.nvlink.startsWith("NVLink"))){
      const a=g.index, b=lastGpus.find(o=>o.index!==a && o.nvlink===g.nvlink)?.index;
      if(idle.includes(a) && idle.includes(b)){ selected.add(a); selected.add(b); break; }
    }
  }
  if(mode==='all') idle.forEach(i => selected.add(i));
  refresh();
}
async function act(url, body){
  const r = await fetch(url, {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)});
  const d = await r.json(); showMsg(d.message); refresh();
}
function startComfy(){ act('/api/start', {port: Number(document.getElementById('port').value), gpus: [...selected].sort()}); }
async function loadOutputs(){
  const r = await fetch('/api/outputs'); const list = await r.json();
  document.getElementById('outputs').innerHTML = list.length ? list.map(f => `
    <div class="row"><span>${f.rel.replaceAll("&","&amp;").replaceAll("<","&lt;")} (${f.size_mb} MB)</span>
    <a href="/files/${encodeURIComponent(f.rel)}" target="_blank">预览 / 下载</a></div>`).join('') : '<span style="color:#8b949e">暂无成片</span>';
}
async function poll(){
  try { await refresh(); document.title='电影工坊'; }
  catch { showMsg('状态不可用，请在电影工坊查看连接状态或检查 panel.log'); }
  finally { setTimeout(poll,3000); }
}
poll(); loadOutputs();
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    def _json(self, obj, code=200):
        data = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def setup(self):
        super().setup()
        self.connection.settimeout(20)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        super().end_headers()

    def do_GET(self):
        if self.headers.get("Host") not in {"localhost", "127.0.0.1:18180"}:
            return self.send_error(403)
        try:
            return self.get_resource()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            self._json({"error":str(exc)}, 503)

    def get_resource(self):
        if self.path == "/health":
            return self._json({"service":"FilmStudio","build":BASE.name,"protocol":2})
        if self.path in {f"/log/{p}" for p in ALLOWED_PORTS}:
            path = STATE/(self.path.split("/")[-1]+".log")
            if not path.exists():
                return self.send_error(404)
            with path.open("rb") as stream:
                stream.seek(max(0, path.stat().st_size-32768))
                data = stream.read(32768)
            self.send_response(200)
            self.send_header("Content-Type","text/plain; charset=utf-8")
            self.send_header("X-Content-Type-Options","nosniff")
            self.end_headers()
            return self.wfile.write(data)
        if self.path == "/":
            data = HTML.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        elif self.path == "/api/status":
            self._json(snapshot())
        elif self.path == "/api/outputs":
            self._json(EXPORTS.recent())
        elif self.path.partition("?")[0] == "/api/exports":
            try:
                query = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
                self._json(EXPORTS.page(int(query.get("limit", ["200"])[0]),
                                        query.get("cursor", [""])[0]))
            except ValueError as exc:
                self._json({"error": str(exc)}, 400)
        elif self.path.startswith(("/files/", "/api/verify/")):
            check = self.path.startswith("/api/verify/")
            prefix = "/api/verify/" if check else "/files/"
            try:
                rel = urllib.parse.unquote(self.path[len(prefix):].partition("?")[0], errors="strict")
                with EXPORTS.verified(rel) as (stream, row):
                    if check:
                        return self._json(row)
                    self.send_response(200)
                    self.send_header("Content-Type", mimetypes.guess_type(rel)[0] or "application/octet-stream")
                    self.send_header("Content-Length", str(row["bytes"]))
                    self.end_headers()
                    left = row["bytes"]
                    while left:
                        chunk = stream.read(min(1048576, left))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        left -= len(chunk)
            except (BrokenPipeError, ConnectionResetError):
                return
            except (OSError, ValueError):
                self.send_error(404)
        else:
            self.send_error(404)

    def do_POST(self):
        if self.headers.get_content_type() != "application/json" or self.headers.get("Origin") != "http://127.0.0.1:18180":
            return self.send_error(403)
        try:
            length = int(self.headers["Content-Length"])
            if not 0 < length <= 4096:
                raise ValueError("请求长度异常")
            body = json.loads(self.rfile.read(length))
            if self.path=="/api/assess":
                pool={g["index"]:g for g in snapshot()["gpus"] if g["idle"]}
                cards=body["gpus"]
                if not cards or cards!=sorted(set(cards)) or any(type(i)!=int or i not in pool for i in cards):
                    raise ValueError("请重新选择空闲显卡")
                return self._json(assess([pool[i] for i in cards],body["preset"],body.get("native",False)))
            if self.path=="/api/trash":
                if self.headers.get("Host")!="127.0.0.1:18180":
                    return self.send_error(403)
                batch=EXPORTS.trash(body["rel"],body["bytes"],body["mtime_ns"],body["sha"])
                return self._json({"ok":True,"message":batch})
            p = body["port"]
            if type(p) is not int or p not in ALLOWED_PORTS:
                raise ValueError("端口无效")
            ok, msg = control(self.path, p, body.get("gpus"),body.get("preset"),body.get("native",False))
        except Exception as e:
            ok, msg = False, str(e)
        self._json({"ok":ok, "message":msg})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    os.umask(0o077)
    singleton = (STATE/"panel-v2.lock").open("a")
    fcntl.flock(singleton, fcntl.LOCK_EX | fcntl.LOCK_NB)
    signal.signal(signal.SIGIO, signal.SIG_IGN)
    EXPORTS.scan()
    threading.Thread(target=scanner, daemon=True).start()
    sock = STATE/"studio-v2.sock"
    sock.unlink(missing_ok=True)
    with socketserver.ThreadingUnixStreamServer(str(sock), Handler) as server:
        print(time.strftime("%F %T"), "FilmStudio ready")
        server.serve_forever()
