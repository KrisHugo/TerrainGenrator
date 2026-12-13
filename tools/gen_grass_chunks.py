"""离线把泊松模板 + R8 密度图烘焙成 GrassScatter 可直接读取的 chunk 点集。

用法：python tools/gen_grass_chunks.py
输出：assets/grass_chunks_8m.bin
格式：
  int32 magic(0x47415353) int32 nx int32 ny int32 cxmin int32 cymin
  float32 tile_size  int32[ nx*ny ] offsets（相对文件起点）
  每块：int32 count, count 对 float32 局部 (x,z)
"""
import math
import random
import struct
from pathlib import Path

from PIL import Image

ROOT = Path("E:/GodotProjects/TerrainGenrator")
ASSETS = ROOT / "assets"
TILE = 8.0
SEED = 1337
RECT = (-94128.0, 170672.0, 256.0, 256.0)
CX_MIN = math.floor(RECT[0] / TILE)
CY_MIN = math.floor(RECT[1] / TILE)
NX = math.ceil(RECT[2] / TILE)
NY = math.ceil(RECT[3] / TILE)

# 泊松模板
with (ASSETS / "grass_poisson_8m.bin").open("rb") as f:
    n = struct.unpack("<i", f.read(4))[0]
    f.read(4)
    pat = [struct.unpack("<ff", f.read(8)) for _ in range(n)]
print("pattern", n)

dimg = Image.open(ASSETS / "density_map.png").convert("L")
W, H = dimg.size
pix = dimg.load()


def density(wx: float, wz: float) -> float:
    u = (wx - RECT[0]) / RECT[2]
    v = (wz - RECT[1]) / RECT[3]
    if not (0 <= u <= 1 and 0 <= v <= 1):
        return 0.0
    fx = u * (W - 1)
    fy = v * (H - 1)
    x0, y0 = int(fx), int(fy)
    x1, y1 = min(x0 + 1, W - 1), min(y0 + 1, H - 1)
    tx, ty = fx - x0, fy - y0
    a, b = pix[x0, y0], pix[x1, y0]
    c, d = pix[x0, y1], pix[x1, y1]
    return ((a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty) / 255.0


out = ASSETS / "grass_chunks_8m.bin"
header_size = 24 + NX * NY * 4
counts = []
payloads = []
total = 0
for cy in range(CY_MIN, CY_MIN + NY):
    for cx in range(CX_MIN, CX_MIN + NX):
        rng = random.Random((cx * 73856093) ^ (cy * 19349663) ^ SEED)
        angle = (SEED + cx * 12 + cy * 78) % (2 * math.pi)
        ca, sa = math.cos(angle), math.sin(angle)
        ox, oz = cx * TILE, cy * TILE
        pts = []
        for px, pz in pat:
            qx = (px - TILE / 2) * ca - (pz - TILE / 2) * sa
            qz = (px - TILE / 2) * sa + (pz - TILE / 2) * ca
            qx = math.fmod(qx + TILE / 2, TILE)
            qz = math.fmod(qz + TILE / 2, TILE)
            if qx < 0:
                qx += TILE
            if qz < 0:
                qz += TILE
            m = density(ox + qx, oz + qz)
            if m <= 0.01 or rng.random() > m:
                continue
            pts.append(struct.pack("<ff", qx, qz))
        counts.append(len(pts))
        total += len(pts)
        payloads.append(struct.pack("<i", len(pts)) + b"".join(pts))

offsets = []
off = header_size
for p in payloads:
    offsets.append(off)
    off += len(p)

with out.open("wb") as f:
    f.write(struct.pack("<iiii", 0x47415353, NX, NY, CX_MIN))
    f.write(struct.pack("<i", CY_MIN))
    f.write(struct.pack("<f", TILE))
    for o in offsets:
        f.write(struct.pack("<i", o))
    for p in payloads:
        f.write(p)

print(f"OK {out} chunks={NX*NY} points={total} avg_per_chunk={total//(NX*NY)} size={out.stat().st_size/1e6:.1f}MB")
