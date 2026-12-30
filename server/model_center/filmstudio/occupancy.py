"""Recheck only this instance's physical GPUs, including during denoising."""
import os
import subprocess
import time


def query(field):
    result=subprocess.run(["nvidia-smi","--query-"+field,"--format=csv,noheader,nounits"],
                          capture_output=True,text=True,timeout=5)
    if result.returncode:raise ValueError("无法核对显卡进程，请检查 nvidia-smi")
    return [tuple(s.strip() for s in line.split(",")) for line in result.stdout.splitlines() if line.strip()]


def assigned():
    ids=os.environ["CUDA_VISIBLE_DEVICES"].split(",")
    mapping={uid:i for i,uid in query("gpu=index,uuid") if i in ids}
    if len(mapping)!=len(ids):
        raise ValueError("无法核对所选物理显卡")
    return mapping


def conflicts(mapping,own):
    return sorted({mapping[uid] for uid,pid in query("compute-apps=gpu_uuid,pid")
                   if uid in mapping and pid not in own})


def yield_cards(mapping,children,release,check,timeout=60):
    own={str(os.getpid())}|{str(p.pid) for _,p in children}
    busy=conflicts(mapping,own)
    if not busy:return False
    release()
    import logging
    logging.warning("FilmStudio: GPU %s 出现其他计算进程，释放推理分片，等待原卡空闲",busy)
    deadline=time.monotonic()+timeout
    while time.monotonic()<deadline:
        check()
        time.sleep(1)
        busy=conflicts(mapping,{str(os.getpid())})
        if not busy:return True
    raise ValueError("GPU "+", ".join(busy)+" 仍有其他计算进程，本次生成已停止。请等原卡空闲后再运行。")
