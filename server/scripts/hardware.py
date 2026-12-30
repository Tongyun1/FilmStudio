"""Conservative template estimates, in MiB. ComfyUI can still use more after edits."""
def assess(rows, preset, native=False):
    if not rows or len(rows)>8: raise ValueError("请选择 1 至 8 张卡")
    h3=preset in ("h3-t2v","h3-i2v","h3-r2v")
    if not h3 and preset not in ("wan-fast","wan-quality"): raise ValueError("未知工作流")
    free=[g["total_mb"]-g["used_mb"] for g in rows]
    older=any((g.get("capability") or 0)<8 for g in rows)
    low=min(free)<16384
    # Wan parallel replicates model weights. Use the native loader if any card is tight.
    native=native or older or (not h3 and low)
    need=[1536]*len(rows)
    stages=[("主模型",0,8192 if h3 else 4608),("文本编码",1,6144 if h3 else 4096),
            ("视频解码",2,6144 if h3 else 4096)]
    if h3:stages.append(("音频解码",3,3072))
    if not native and len(rows)>1:
        stages += [("并行推理",i,8192 if h3 else 14336) for i in range(len(rows))]
    reasons=[]
    for name,index,mib in stages:
        i=min(index,len(rows)-1)
        need[i]=max(need[i],mib)
        if free[i]<mib:
            reasons.append(f"GPU {rows[i]['index']} 的{name}预计需要 {mib} MiB，当前空闲 {free[i]} MiB")
    if reasons: raise ValueError(reasons[0]+"。请换卡或选择更轻的工作流")
    return dict(native=native,low=low,required_mb=need)
