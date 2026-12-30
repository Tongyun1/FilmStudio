"""ComfyUI boundary for the isolated H3 workers. No public ports or pickle."""
import json
import logging
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time

import torch
from safetensors.torch import load_file,save_file
import comfy.model_management as mm
from .budget import h3_plan
from .occupancy import assigned, yield_cards, conflicts

MiB=1024**2


class DiffusersTeam(torch.nn.Module):
    def __init__(self,path):
        super().__init__()
        self.devices_by_uuid=assigned()
        self.path=path
        self.version=self.identity()
        self.history=None
        self.workers=[]
        self.scratch=None
        self.calls=0
        self.fallback=False
        self.peaks=[]
        self.max_tokens=0

    def identity(self):
        stat=os.stat(self.path)
        return stat.st_dev,stat.st_ino,stat.st_size,stat.st_mtime_ns,stat.st_ctime_ns

    def record(self):
        # Store allocator peaks only, never the prompt or references. For a
        # repeated shape with less room, avoid retrying an unsafe full plan.
        if not self.history or not self.calls:return
        try:
            self.history.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=self.history.parent,mode="w",delete=False) as f:
                json.dump(dict(peaks=self.peaks,conservative=self.fallback),f)
            os.replace(f.name,self.history)
        except OSError:
            logging.warning("FilmStudio: 无法保存推理显存记录")

    def release(self,*args):
        if not self.workers and not self.scratch:return
        for sock,p in self.workers:
            sock.close()
        deadline=time.monotonic()+3
        for sock,p in self.workers:
            try:p.wait(timeout=max(0,deadline-time.monotonic()))
            except subprocess.TimeoutExpired:p.terminate()
        for _,p in self.workers:
            try:p.wait(timeout=2)
            except subprocess.TimeoutExpired:p.kill();p.wait()
        self.workers.clear()
        if self.scratch:
            self.scratch.cleanup()
            self.scratch=None
        logging.info("FilmStudio Diffusers released: %d passes, peak allocated MiB %s",self.calls,self.peaks)
        self.record()
        self.calls=0

    def wait(self,timeout):
        pending={s:i for i,(s,_) in enumerate(self.workers)}
        end=time.monotonic()+timeout
        result=[None]*len(pending)
        while pending:
            mm.throw_exception_if_processing_interrupted()
            if time.monotonic()>end:
                raise TimeoutError("推理进程响应超时")
            for s in select.select(list(pending),[],[],0.25)[0]:
                i=pending.pop(s)
                msg=s.recv(2048).decode(errors="replace")
                if not msg or msg.startswith("error"):
                    raise RuntimeError(f"Diffusers rank {i} "+(msg or "异常退出"))
                result[i]=msg
        return result

    def start(self,tokens):
        start=time.monotonic()
        ids=os.environ["CUDA_VISIBLE_DEVICES"].split(",")
        if len(ids)!=torch.cuda.device_count() or not all(c.isdigit() for c in ids):
            raise ValueError("实例显卡映射已改变")
        devices=[torch.device("cuda",i) for i in range(len(ids))]
        if self.version!=self.identity():
            raise ValueError("模型文件已变化，请重新加载工作流")
        # In a single-card instance the completed Qwen encoder can still
        # occupy ~15 GiB. Preserve the active denoiser, free only this
        # ComfyUI process's inactive encoders/VAEs.
        keep=[m for m in mm.current_loaded_models if m.model is not None and
              hasattr(m.model.model,"diffusion_model")]
        for i,d in enumerate(devices):
            if i or any(self is block for m in keep for block in
                        getattr(m.model.model.diffusion_model,"blocks",())):
                mm.free_memory(1e30,d,keep_loaded=keep)
        torch.cuda.empty_cache()
        free=[torch.cuda.mem_get_info(d)[0]//MiB for d in devices]
        self.history=Path.home()/".local/state/comfy-studio/h3-peaks"/(
            f"{Path(self.path).stem}-{len(ids)}-{(tokens+2047)//2048}.json")
        try:
            prev=json.loads(self.history.read_text())
            if not prev["conservative"] and any(p+3072>f for p,f in zip(prev["peaks"],free)):
                self.fallback=True
                logging.info("FilmStudio: 本次余量低于历史峰值安全线，使用低显存模式")
        except (OSError,KeyError,ValueError,TypeError):
            pass
        plans=h3_plan(free,tokens,self.fallback)
        self.max_tokens=tokens
        self.peaks=[]
        self.scratch=tempfile.TemporaryDirectory(prefix="filmstudio-",dir="/dev/shm")
        root=Path(self.scratch.name)
        (root/"config").write_text(json.dumps(dict(path=self.path,plans=plans)))
        logging.info("FilmStudio Diffusers 0.44.0: GPU %s, tokens %d, free MiB %s, plan %s",ids,tokens,free,plans)
        for rank,gpu in enumerate(ids):
            sock,child=socket.socketpair(type=socket.SOCK_SEQPACKET)
            env=dict(os.environ,CUDA_VISIBLE_DEVICES=gpu,OMP_NUM_THREADS="2",MKL_NUM_THREADS="2",
                     HF_HUB_OFFLINE="1",HF_HUB_DISABLE_TELEMETRY="1",NCCL_P2P_LEVEL="NVL",
                     PYTORCH_CUDA_ALLOC_CONF="backend:native",NCCL_SOCKET_IFNAME="lo")
            with child:
                p=subprocess.Popen([sys.executable,"-I",str(Path(__file__).with_name("diffusion_worker.py")),
                        str(child.fileno()),str(root),str(rank)],pass_fds=(child.fileno(),),
                        stdin=subprocess.DEVNULL,env=env)
            self.workers.append((sock,p))
        if self.wait(900)!=["ready"]*len(ids):
            raise RuntimeError("Diffusers 初始化失败")
        logging.info("FilmStudio Diffusers %d GPUs ready in %.2fs",len(ids),time.monotonic()-start)

    def forward(self,x,t_emb,mod_segments,rope_freqs,transformer_options=None,**kwargs):
        rows=torch.full((len(x),),-1,dtype=torch.long)
        for lo,hi,r in mod_segments:
            rows[lo:hi]=r.cpu() if torch.is_tensor(r) else r
        if rows.min()<0 or rows.max()>=3*len(t_emb):
            raise ValueError("H3 多模态序列索引异常")
        if self.workers and len(x)>self.max_tokens:
            self.release()
        for attempt in range(2):
            try:
                yield_cards(self.devices_by_uuid,self.workers,self.release,mm.throw_exception_if_processing_interrupted)
                if not self.workers:
                    self.start(len(x))
                    if yield_cards(self.devices_by_uuid,self.workers,self.release,mm.throw_exception_if_processing_interrupted):
                        self.start(len(x))
                        own={str(os.getpid())}|{str(p.pid) for _,p in self.workers}
                        if conflicts(self.devices_by_uuid,own):
                            raise ValueError("显卡被其他任务反复占用，请稍后重试")
                root=Path(self.scratch.name)
                data={"x":x.cpu().contiguous(),"t":t_emb.cpu().contiguous(),"rows":rows,"rope":rope_freqs.cpu().contiguous()}
                if os.statvfs(root).f_bavail*os.statvfs(root).f_frsize < sum(v.nbytes for v in data.values())*3+64*MiB:
                    raise MemoryError("共享内存空间不足")
                save_file(data,str(root/"input"))
                for sock,_ in self.workers:sock.send(b"step")
                self.peaks=list(map(int,self.wait(600)))
                self.calls+=1
                y=load_file(str(root/"output"))["y"].to(x.device,x.dtype)
                for name in ("input","output"):(root/name).unlink()
                return y
            except BaseException as exc:
                self.release()
                if self.fallback or attempt or not isinstance(exc,(OSError,RuntimeError)) or isinstance(exc,mm.InterruptProcessingException):
                    raise
                logging.warning("FilmStudio: %s. 保留当前采样输入，重启进程并改用低显存逐层卸载",exc)
                self.fallback=True
