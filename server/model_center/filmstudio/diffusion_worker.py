"""One isolated Hugging Face Diffusers denoiser rank per GPU, no network API."""
import os
import sys
import json
import socket
import traceback
from pathlib import Path
from datetime import timedelta

# Only these child processes import the pinned library. Do not modify ComfyUI.
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/"runtimes/diffusers-0.44.0"))
import torch
from torch import nn
from torch.nn import functional as F
import torch.distributed as dist
from safetensors import safe_open
from safetensors.torch import load_file,save_file
import diffusers
from diffusers.models.transformers.transformer_minimax_h3 import MiniMaxH3TransformerBlock

MiB=1024**2


class Projection(nn.Module):
    """Retain compressed weights, optionally on CPU, until this layer executes."""
    def __init__(self, raw, scale, mode):
        super().__init__()
        if raw.dtype!=torch.float8_e4m3fn or scale.numel()!=1:
            raise ValueError("仅支持逐张量缩放 FP8")
        self.scale=scale.to("cuda",torch.bfloat16)
        self.weight=raw.contiguous() if mode=="cpu" else raw.cuda()
        if mode=="bf16":
            self.weight=self.weight.bfloat16().mul_(self.scale)
            self.scale=None

    def forward(self,x):
        w=self.weight
        if self.scale is not None:
            w=w.cuda().bfloat16().mul_(self.scale)
        return F.linear(x,w)


class Curve(nn.Module):
    """Pruned H3 stores interpolated coordinates; no SiLU on this projection."""
    def __init__(self,w,b):
        super().__init__()
        self.w=w.to("cuda",torch.float32)
        self.b=b.to("cuda",torch.float32)

    def forward(self,t):
        return F.linear(t.float(),self.w,self.b).view(-1,6*5376).bfloat16().chunk(6,-1)


def reduce_output(module,args,out):
    dist.all_reduce(out)
    return out


def build(f,layer,offset,plan,world):
    h=plan["heads"]
    with torch.device("meta"):
        b=MiniMaxH3TransformerBlock(5376,h,128,h*256,8,1e-5,1e-5)
    def get(key):
        return f.get_tensor(f"blocks.{layer}."+key)
    mode="cpu" if layer>=plan["layers"] else ("bf16" if plan["expanded"] else "fp8")
    def proj(name,axis,order,width):
        raw=get(name+".weight")
        step=raw.size(axis)//len(order)
        if step!=56*width:
            raise ValueError("H3 权重维度不匹配")
        parts=[raw.narrow(axis,i*step+offset*width,h*width) for i in order]
        # uint8 avoids CPU float8 math and preserves checkpoint bytes.
        shard=torch.cat([p.contiguous().view(torch.uint8) for p in parts],axis).view(raw.dtype)
        return Projection(shard,get(name+".weight_scale"),mode)
    a=b.attn
    a.fused_projections=True
    a.to_qkv=proj("attn.qkv_proj",0,[0,1,2],128)
    a.to_q=a.to_k=a.to_v=None
    a.to_out[0]=proj("attn.out_proj",1,[0],128)
    # ComfyUI stores [gate, value]. Diffusers SwiGLU expects [value, gate].
    b.ff.net[0].proj=proj("mlp.fc1",0,[1,0],256)
    b.ff.net[2]=proj("mlp.fc2",1,[0],256)
    for norm,name in [(a.norm_q,"attn.q_norm"),(a.norm_k,"attn.k_norm"),(b.norm1,"norm1"),(b.norm2,"norm2")]:
        norm.weight=nn.Parameter(get(name+".weight").to("cuda",torch.bfloat16),requires_grad=False)
    b.adaln_proj=Curve(get("adaln_proj.linear.weight"),get("adaln_proj.linear.bias"))
    if world>1:
        a.to_out[0].register_forward_hook(reduce_output)
        b.ff.net[2].register_forward_hook(reduce_output)
    return b.eval()


@torch.inference_mode()
def run(sock,root,rank):
    if diffusers.__version__!="0.44.0" or torch.cuda.device_count()!=1:
        raise RuntimeError("Diffusers 版本或可见设备不符合要求")
    cfg=json.loads((root/"config").read_text())
    plans=cfg["plans"]
    world=len(plans)
    plan=plans[rank]
    free,total=torch.cuda.mem_get_info()
    limit=min(plan["limit"],free//MiB-1024)
    if limit<2048:
        raise MemoryError("启动期间可用显存下降")
    torch.cuda.set_per_process_memory_fraction(limit*MiB/total)
    if world>1:
        dist.init_process_group("nccl",init_method=(root/"nccl").as_uri(),rank=rank,
                                world_size=world,timeout=timedelta(seconds=180))
    offset=sum(p["heads"] for p in plans[:rank])
    with safe_open(cfg["path"],framework="pt",device="cpu") as f:
        blocks=[build(f,i,offset,plan,world) for i in range(50)]
    torch.cuda.synchronize()
    sock.send(b"ready")
    while sock.recv(32)==b"step":
        data=load_file(str(root/"input"),device="cpu")
        x=data["x"].to("cuda",torch.bfloat16).unsqueeze(0)
        t=data["t"].cuda()
        idx=data["rows"].cuda()
        table=data["rope"].cuda()[0,:,0]
        rope=tuple(table[...,i,0].repeat(1,2) for i in (0,1))
        del data
        for b in blocks:
            x=b(x,t,idx,rope)
        if rank==0:
            y=x[0].cpu()
            if not torch.isfinite(y).all():
                raise ValueError("H3 计算结果含有非有限值")
            save_file({"y":y.contiguous()},str(root/"output"))
        torch.cuda.synchronize()
        del x,t,idx,table,rope
        sock.send(str(torch.cuda.max_memory_allocated()//MiB).encode())
    if world>1:
        dist.destroy_process_group()


if __name__=="__main__":
    channel=socket.socket(fileno=int(sys.argv[1]))
    try:
        run(channel,Path(sys.argv[2]),int(sys.argv[3]))
    except Exception as e:
        traceback.print_exc()
        channel.send(("error "+type(e).__name__+" "+str(e)[:300]).encode())
        sys.exit(1)
