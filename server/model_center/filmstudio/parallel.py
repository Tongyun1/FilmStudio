"""Managed H3 Diffusers workers and in-process Wan sequence parallelism."""
import copy
import logging
import time

import torch
import folder_paths
from torch import nn
from torch.nn import functional as F
import nodes
import comfy.model_management as mm
from .engine import DiffusersTeam
from comfy.patcher_extension import CallbacksMP
from comfy.ldm.wan.model import apply_rope1, modulate

GiB = 1024**3


class Team(nn.Module):
    def __init__(self,blocks,count):
        super().__init__()
        # Plain tuple keeps the original checkpoint on the host. The patcher's
        # normal .to(cuda:0) must not also materialize the whole stack there.
        self.source=tuple(blocks)
        self.devices=[torch.device("cuda",i) for i in range(count)]
        self.weights=None
        self.calls=0

    def release(self,*args):
        if self.weights is not None:
            self.weights=None
            torch.cuda.empty_cache()
            logging.info("FilmStudio %s released after %d passes",type(self).__name__,self.calls)

    def ready(self,x):
        if not self.weights:
            for d in self.devices[1:]:
                mm.free_memory(1e30,d)
            torch.cuda.empty_cache()
            self.calls=0
            start=time.monotonic()
            self.weights=self.build(x.dtype)
            logging.info("FilmStudio %s • %d GPUs, %d layers, %.2fs setup, VRAM GiB %s",
                type(self).__name__,len(self.devices),len(self.source),time.monotonic()-start,
                [round(torch.cuda.memory_allocated(d)/GiB,2) for d in self.devices])
        self.calls+=1


class WanTeam(Team):
    """Sequence parallelism. Local queries attend to unpadded global K/V."""
    def build(self,dtype):
        def replica(b,d):
            params={id(p):nn.Parameter(p.to(device=d,dtype=dtype,non_blocking=True),requires_grad=False)
                    for p in b.parameters()}
            return copy.deepcopy(b,params).to(device=d)
        return [[replica(b,d) for d in self.devices] for b in self.source]

    def forward(self,x,e,freqs,context,context_img_len=None,transformer_options=None,**kwargs):
        self.ready(x)
        count=len(self.devices)
        batch,length,width=x.shape
        size=(length+count-1)//count
        xs=[];cs=[];rs=[];ts=[];indices=[]
        for i,d in enumerate(self.devices):
            lo,hi=i*size,min((i+1)*size,length)
            xs.append(x[:,lo:hi].contiguous().to(d))
            cs.append(context.to(d))
            rs.append(freqs[:,lo:hi].to(d))
            ts.append(e.to(d))
            indices.append(torch.arange(lo,hi,device=d)//((length+e.size(1)-1)//e.size(1)))
        for blocks in self.weights:
            mm.throw_exception_if_processing_interrupted()
            qs=[];kv=[];gates=[]
            for i,b in enumerate(blocks):
                a=b.self_attn
                m=b.modulation.unsqueeze(0)+ts[i]
                if m.shape[1]>1:m=m.index_select(1,indices[i])
                params=m.unbind(2)
                gates.append(params)
                h=modulate(xs[i],b.norm1,params[0],params[1])
                def heads(z):return z.view(batch,h.size(1),a.num_heads,a.head_dim)
                qs.append(apply_rope1(heads(a.norm_q(a.q(h))),rs[i]))
                k=apply_rope1(heads(a.norm_k(a.k(h))),rs[i])
                pair=torch.stack([k,heads(a.v(h))],dim=1).transpose(1,2).transpose(0,1).contiguous()
                kv.append(F.pad(pair,(0,0,0,0,0,0,0,0,0,size-pair.size(0))) if pair.size(0)!=size else pair)
            gathered=[p.new_empty((size*count,*p.shape[1:])) for p in kv]
            torch.cuda.nccl.all_gather(kv,gathered)
            for i,b in enumerate(blocks):
                a=b.self_attn
                k,v=gathered[i][:length].permute(2,1,3,0,4).unbind(0)
                y=F.scaled_dot_product_attention(qs[i].transpose(1,2),k,v)
                params=gates[i]
                h=torch.addcmul(xs[i],a.o(y.transpose(1,2).reshape_as(xs[i])),params[2])
                h=h+b.cross_attn(b.norm3(h),cs[i],context_img_len=context_img_len,transformer_options={})
                xs[i]=torch.addcmul(h,b.ffn(modulate(h,b.norm2,params[3],params[4])),params[5])
        return torch.cat([part.to(x.device) for part in xs],dim=1)


class FilmStudioLoader(nodes.UNETLoader):
    CATEGORY="电影工坊"
    FUNCTION="load_parallel"

    def load_parallel(self,unet_name,weight_dtype):
        model,=self.load_unet(unet_name,weight_dtype)
        count=torch.cuda.device_count()
        network=model.model.diffusion_model
        if type(network).__name__=="MiniMaxH3Model":
            if unet_name not in ("minimax_h3_fl2va_pruned_fp8_scaled.safetensors",
                                  "minimax_h3_ref2va_pruned_fp8_scaled.safetensors"):
                return (model,)
            engine=DiffusersTeam(folder_paths.get_full_path_or_raise("diffusion_models",unet_name))
        elif count<2:
            return (model,)
        elif type(network).__name__=="WanModel" and unet_name=="wan2.2_ti2v_5B_fp16.safetensors":
            engine=WanTeam(network.blocks,count)
        else:
            raise ValueError("该模型尚未适配电影工坊多卡并行，请使用标准 UNETLoader")
        network.blocks=nn.ModuleList([engine])
        model.size=0
        model.add_callback(CallbacksMP.ON_CLEANUP,engine.release)
        model.add_callback(CallbacksMP.ON_DETACH,engine.release)
        return (model,)
