"""离线生成 8m 泊松盘模板点集（Bridson 算法），供 GrassScatter 运行时平铺复用。

用法：python tools/gen_poisson_pattern.py
输出：assets/grass_poisson_8m.bin
格式：int32 count, float32 tile_size, 然后 count 对 float32 (x,z)
"""
import math
import random
from pathlib import Path
import struct

import numpy as np

TILE = 8.0
DENSITY = 800.0  # 每平方米目标株数
K = 30
SEED = 20261213

# Bridson 点最小间距 r 等价于半径 r/2 的圆盘六方密堆，
# 面密度约 2.0/(pi*r^2)，反解 r 使点数接近 DENSITY。
R = math.sqrt(2.0 / (math.pi * DENSITY))
CELL = R / math.sqrt(2.0)
GW = math.ceil(TILE / CELL)

rng = random.Random(SEED)
grid = np.full((GW, GW), -1, dtype=np.int32)
points: list[tuple[float, float]] = []
active: list[int] = []


def add(x: float, y: float) -> None:
    idx = len(points)
    points.append((x, y))
    active.append(idx)
    gx = min(int(x / CELL), GW - 1)
    gy = min(int(y / CELL), GW - 1)
    grid[gx, gy] = idx


add(rng.random() * TILE, rng.random() * TILE)
while active:
    ai = rng.randrange(len(active))
    idx = active[ai]
    x, y = points[idx]
    placed = False
    for _ in range(K):
        ang = rng.random() * 2.0 * math.pi
        rad = R * (1.0 + rng.random())
        nx, ny = x + math.cos(ang) * rad, y + math.sin(ang) * rad
        if not (0.0 <= nx < TILE and 0.0 <= ny < TILE):
            continue
        gx = int(nx / CELL)
        gy = int(ny / CELL)
        ok = True
        for ix in range(max(0, gx - 2), min(GW, gx + 3)):
            for iy in range(max(0, gy - 2), min(GW, gy + 3)):
                j = grid[ix, iy]
                if j < 0:
                    continue
                px, py = points[j]
                if (px - nx) ** 2 + (py - ny) ** 2 < R * R:
                    ok = False
                    break
            if not ok:
                break
        if ok:
            add(nx, ny)
            placed = True
            break
    if not placed:
        active.pop(ai)

out = Path("E:/GodotProjects/TerrainGenrator/assets")
out.mkdir(exist_ok=True)
path = out / "grass_poisson_8m.bin"
with path.open("wb") as f:
    f.write(struct.pack("<i", len(points)))
    f.write(struct.pack("<f", TILE))
    for x, y in points:
        f.write(struct.pack("<ff", x, y))
print(f"OK {path} points={len(points)} density={len(points) / (TILE * TILE):.1f}/m2 r={R:.4f}")
