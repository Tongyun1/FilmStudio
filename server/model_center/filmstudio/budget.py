"""MiB budgets for the two 50-layer, 56-head pruned Comfy-Org H3 models."""
import math


def h3_plan(free, tokens, conservative=False):
    if not 1 <= len(free) <= 8 or tokens < 1:
        raise ValueError("无效的显卡或序列长度")
    # 5376 channels in bf16, plus per-token modulation, FFN, attention,
    # CUDA context, NCCL and transient dequantization. Keep 1.5 GiB outside
    # each allocator. This is an estimate, not a reservation against other jobs.
    row = tokens * 5376 * 2 / 2**20
    limits = [int(m) - 1536 for m in free]
    space = [int(m - 2304 - 15*row) for m in limits]
    if min(space) < 768:
        raise MemoryError(f"可用显存不足。各卡空闲 {free} MiB，序列 {tokens}，请减小画幅、时长或另选显卡")
    # A matched unit consists of one 128-wide head + 256 MLP channels.
    # 50 * 5376 * (4*128 + 3*256) bytes = 328.125 MiB in FP8.
    heads = [1]*len(space)
    for _ in range(56-len(space)):
        # Balance compute while the next head fits in expanded form. When
        # tight, weight the remainder by the spare memory, never by total VRAM.
        def cost(i):
            n = heads[i]+1
            return max(n, n*660*math.ceil(56/len(space))/space[i]), heads[i], -space[i]
        heads[min(range(len(space)),key=cost)] += 1
    plans=[]
    for h, cap, room in zip(heads, limits, space):
        expanded = not conservative and room >= h*660
        layers = 50 if expanded else max(0,min(50, int((room-400)*50/(330*h))))
        if conservative:
            layers = min(24,layers//2)
        plans.append(dict(heads=h, limit=cap, layers=layers, expanded=expanded))
    return plans
