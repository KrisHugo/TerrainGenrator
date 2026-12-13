"""任务 2 验收材料装配：总览图 + 场景树/Inspector + 跑动动图。"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

OUT = Path("E:/GodotProjects/TerrainGenrator/baseline/grass_scatter")
FONT = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 20)
FS = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 15)
FT = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 30)
BG = (16, 22, 28)
FG = (232, 238, 242)
ACC = (255, 170, 70)

report = (OUT / "scatter_report.txt").read_text(encoding="utf-8")
info = [
    "=== 场景树（运行时节点） ===",
    "GrassScatter [Node3D]  script=scripts/GrassScatter.gd",
    "  ├─ Tier0_Full   [MultiMeshInstance3D]  完整十字草 mesh",
    "  ├─ Tier1_Cross3 [MultiMeshInstance3D]  3 片交叉简化",
    "  └─ Tier2_Card   [MultiMeshInstance3D]  贴片 + Alpha Clip",
    "",
    "=== Inspector 关键参数 ===",
    "density_map / height_map : assets/density_map.png / height_map.png (R8)",
    "terrain_rect             : (-94128, 170672, 256, 256) m",
    "tile_size / radius       : 8 m / 64 m",
    "near density             : 800 株/m²（白区泊松盘实际 789/m²）",
    "lod_near / lod_mid       : 15 m / 40 m",
    "随机旋转 0~360° / 倾斜 ±12° / 高度缩放 0.8~1.2",
    "坡面朝向                 : 高度图中心差分法线",
    "LOD 点数子集             : [1, 2, 10]（前缀式超集，无跳变）",
    "",
    "=== 实测 ===",
    report.strip().replace("\n", " | "),
]

(OUT / "scene_tree_and_inspector.txt").write_text("\n".join(info) + "\n", encoding="utf-8")

# 总览
canvas = Image.new("RGB", (1500, 1020), BG)
d = ImageDraw.Draw(canvas)
d.text((28, 18), "任务 2  泊松盘撒点 + 密度图 + 分块 LOD · Forward+ 验收", font=FT, fill=FG)
d.text((30, 58), "1.13M 株 / 3 个草 MultiMesh / 中位 13.3ms / 跑动无重建卡顿", font=FS, fill=ACC)
shots = [("01_top.png", "俯视：无规则网格排列"), ("02_eye.png", "平视：草层遮挡，不透地面"), ("03_running.png", "跑动后：实时跟随")]
for i, (name, cap) in enumerate(shots):
    im = Image.open(OUT / name).convert("RGB").resize((700, 394), Image.LANCZOS)
    x, y = 28 + (i % 2) * 724, 100 + (i // 2) * 430
    canvas.paste(im, (x, y))
    d.text((x + 4, y + 400), cap, font=FS, fill=FG)
d.rounded_rectangle((28, 530, 1472, 990), radius=10, outline=(70, 86, 96), width=2)
y = 545
for line in info:
    d.text((44, y), line, font=FS, fill=ACC if line.startswith("===") else FG)
    y += 23 if line else 10
canvas.save(OUT / "验收总览.png")

# 独立场景树/Inspector 图
solo = Image.new("RGB", (1100, 620), BG)
ds = ImageDraw.Draw(solo)
ds.text((26, 20), "场景树 + Inspector 关键参数", font=FT, fill=FG)
y = 70
for line in info:
    ds.text((26, y), line, font=FS, fill=ACC if line.startswith("===") else FG)
    y += 24 if line else 10
ds.rectangle((18, 16, 1082, min(y + 20, 604)), outline=(70, 86, 96), width=2)
solo.save(OUT / "scene_tree_inspector.png")

# 跑动 GIF
frames = []
for p in sorted(OUT.glob("anim_*.png")):
    frames.append(Image.open(p).convert("RGB").resize((520, 293), Image.LANCZOS))
if frames:
    frames[0].save(OUT / "running.gif", save_all=True, append_images=frames[1:],
                   duration=120, loop=0, optimize=True)
print("OK", OUT, "frames", len(frames))
