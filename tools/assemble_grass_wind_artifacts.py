"""任务 3/4 验收材料装配：总览图 + 场景树/Inspector + 草浪 time-lapse GIF。"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

OUT = Path("E:/GodotProjects/TerrainGenrator/baseline/grass_wind")
FS = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 15)
FT = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 30)
BG = (16, 22, 28)
FG = (232, 238, 242)
ACC = (255, 170, 70)

report = (OUT / "wind_report.txt").read_text(encoding="utf-8")
runrep = (OUT / "wind_running_report.txt").read_text(encoding="utf-8")
info = [
    "=== 场景树（运行时节点） ===",
    "GrassScatter [Node3D]  script=scripts/GrassScatter.gd",
    "  ├─ Tier0_Full   [MultiMeshInstance3D]  完整十字草 mesh + 风",
    "  ├─ Tier1_Cross3 [MultiMeshInstance3D]  3 片交叉简化 + 风",
    "  └─ Tier2_Card   [MultiMeshInstance3D]  贴片 + Alpha Clip + 风",
    "",
    "=== Inspector 关键参数 ===",
    "shader         : shaders/grass_wind.gdshader",
    "render_mode    : cull_disabled, depth_prepass_alpha",
    "wind_direction : (0.82, -0.15, 0.55) 非零向量（避坑1）",
    "wind_strength  : 0.44 m 尖端最大位移（34% 株高）",
    "阵风层          : 世界 XZ 滚动 FBM 噪声，波宽 15 m",
    "抖动层          : sin(TIME*15+phase)，phase=世界 hash（非 INSTANCE_ID）",
    "贝塞尔弯曲      : p0根→p1刚度→p2风向×弯曲→p3尖端；×pow(UV.y,1.4)",
    "sin 重映射      : (-1,1)→(0,1) 只倒下回摆不左右甩",
    "shadow/depth   : 位移在 vertex()，shadow/depth_prepass pass 同步",
    "NORMAL         : 向地形法线混合（实例 Y 轴）",
    "AO/SSS/Fresnel : pow(1-UV.y,5) / 上半段假透光 / pow(1-dot(N,V),4)",
    "",
    "=== 验收数据 ===",
]
info += [l for l in report.strip().splitlines() if l.startswith("PASS tip_swing") or l.startswith("PASS root_fixed") or l.startswith("SUMMARY")]
info += [l for l in runrep.strip().splitlines() if l.strip()]

(OUT / "scene_tree_and_inspector.txt").write_text("\n".join(info) + "\n", encoding="utf-8")

SHOTS = [
    ("01_wind_eye.png", "眼平视：整片草浪，尖端大幅摆动"),
    ("02_wind_off.png", "关风对照：完全静止，无抽搐"),
    ("03_backlit_sss.png", "逆光：草尖透光 + 菲涅尔边缘光"),
]

# 总览：上排 3 张图，下方信息框（互不重叠）
W = 1500
canvas = Image.new("RGB", (W, 1080), BG)
d = ImageDraw.Draw(canvas)
d.text((28, 18), "任务 3+4  整片草浪 + 风格化光照 · Forward+ 验收", font=FT, fill=FG)
d.text((30, 58), "FBM 阵风波前 / sin 抖动去同步 / 贝塞尔弯曲根不动 · 双色梯度+SSS+菲涅尔+AO", font=FS, fill=ACC)
for i, (name, cap) in enumerate(SHOTS):
    p = OUT / name
    if not p.exists():
        continue
    im = Image.open(p).convert("RGB").resize((470, 264), Image.LANCZOS)
    x = 28 + i * 490
    canvas.paste(im, (x, 92))
    d.text((x + 2, 362), cap, font=FS, fill=FG)
# 信息框（定高，双栏）
d.rounded_rectangle((28, 400, W - 28, 1060), radius=10, outline=(70, 86, 96), width=2)
nonempty = [l for l in info if l.strip()]
half = (len(nonempty) + 1) // 2
for ci, group in enumerate((nonempty[:half], nonempty[half:])):
    y = 416
    for line in group:
        d.text((44 + ci * 720, y), line[:52], font=FS, fill=ACC if line.startswith("===") else FG)
        y += 26
canvas.save(OUT / "验收总览.png")

# 独立场景树/Inspector 图
solo = Image.new("RGB", (1100, 640), BG)
ds = ImageDraw.Draw(solo)
ds.text((26, 20), "场景树 + Inspector 关键参数（任务 3/4）", font=FT, fill=FG)
y = 70
for line in nonempty:
    ds.text((26, y), line, font=FS, fill=ACC if line.startswith("===") else FG)
    y += 24
ds.rectangle((18, 16, 1082, min(y + 20, 624)), outline=(70, 86, 96), width=2)
solo.save(OUT / "scene_tree_inspector.png")

# 草浪 time-lapse GIF
frames = []
for p in sorted(OUT.glob("wave_*.png")):
    frames.append(Image.open(p).convert("RGB").resize((520, 293), Image.LANCZOS))
if frames:
    frames[0].save(OUT / "wind_wave.gif", save_all=True, append_images=frames[1:],
                   duration=110, loop=0, optimize=True)
print("OK", OUT, "wave frames", len(frames))
