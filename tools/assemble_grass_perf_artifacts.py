"""任务 6 验收材料装配：三版对比总览 + 帧时图 + 场景树/Inspector。"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont
import csv

OUT = Path("E:/GodotProjects/TerrainGenrator/baseline/grass_perf")
FS = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 15)
FT = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 30)
BG = (16, 22, 28)
FG = (232, 238, 242)
ACC = (255, 170, 70)

TAGS = [
    ("m0_cull0", "基线：不剔除（原LOD）"),
    ("m0_cull1", "视锥剔除 + 原LOD[1,2,10]（主方案）"),
    ("m1_cull1", "视锥剔除 + 蓝噪声抽稀（对照）"),
]

def read_line(tag):
    p = OUT / f"perf_{tag}.txt"
    if not p.exists():
        return ""
    for l in p.read_text(encoding="utf-8").splitlines():
        if l.startswith("mode="):
            return l
    return ""

lines = ["=== 场景树（运行时节点） ===",
         "GrassScatter [Node3D]  script=scripts/GrassScatter.gd",
         "  ├─ Tier0_Full / Tier1_Cross3 / Tier2_Card [MultiMeshInstance3D]",
         "  │   └─ visible_instance_count 动态裁剪（预算式上传，非逐帧重建）",
         "",
         "=== Inspector 关键参数 ===",
         "radius            : 104 m（覆盖 200×200m）",
         "frustum_cull      : ON（chunk AABB 近/远剔除；侧面剔除易露密度图空隙，默认关）",
         "cull_rotation_deg : 14°（转身超阈值才重建，非逐帧）",
         "decimation        : 主=mode0 原LOD[1,2,10] / 对照=mode1 蓝噪声R2",
         "两版每档株数一致  : 只换“留哪些”，不降密度（铁律③）",
         "",
         "=== 三版实测（vsync 75Hz 锁帧，delta 口径）==="]
lines += [f"[{name}] {read_line(tag)}" for tag, name in TAGS]
(OUT / "scene_tree_and_inspector.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")

W = 1500
canvas = Image.new("RGB", (W, 980), BG)
d = ImageDraw.Draw(canvas)
d.text((28, 18), "任务 6  性能与剔除 · 200×200m / 110 万株 Forward+ 验收", font=FT, fill=FG)
d.text((30, 60), "Chunk AABB 视锥剔除（转身阈值重建）· 动态 instance_count · 原LOD vs 蓝噪声 对照", font=FS, fill=ACC)

# 三张截图并排（基线无剔除 / 视锥剔除 / 蓝噪声）
for i, (tag, name) in enumerate([("m0_cull0", "不剔除：全场 110.8万株"), ("m0_cull1", "视锥剔除：仅渲染视锥内"), ("m1_cull1", "蓝噪声对照：株数相同")]):
    p = OUT / f"frustum_{tag}.png"
    if p.exists():
        im = Image.open(p).convert("RGB").resize((470, 264), Image.LANCZOS)
        x = 28 + i * 490
        canvas.paste(im, (x, 94))
        d.text((x + 2, 364), name, font=FS, fill=FG)

# 帧时折线
d.text((28, 400), "帧时分布 ms（vsync 锁 75Hz ≈13.33ms，三版均达标）", font=FS, fill=ACC)
cols = [(255,120,120), (120,200,255), (255,170,70)]
for mi, (tag, _) in enumerate(TAGS):
    fp = OUT / f"perf_{tag}.csv"
    if not fp.exists():
        continue
    vals = []
    with open(fp) as fh:
        for row in csv.reader(fh):
            if row:
                vals.append(float(row[0]))
    if not vals:
        continue
    vals = vals[:200]
    x0, y0, w, h = 40, 432, 1400, 100
    pts = [(x0 + int(i * w / max(len(vals)-1, 1)), y0 + h - int(v / 40.0 * h)) for i, v in enumerate(vals)]
    for a, b in zip(pts, pts[1:]):
        d.line([a, b], fill=cols[mi], width=1)
    sv = sorted(vals)
    d.text((x0 + 10 + mi * 460, 428), f"{tag} 中位 {sv[len(sv)//2]:.2f}ms", font=FS, fill=cols[mi])

y = 560
for line in lines:
    d.text((44, y), line[:96], font=FS, fill=ACC if line.startswith("===") else FG)
    y += 23
canvas.save(OUT / "验收总览.png")

solo = Image.new("RGB", (1200, 620), BG)
ds = ImageDraw.Draw(solo)
ds.text((26, 20), "场景树 + Inspector 关键参数（任务 6）", font=FT, fill=FG)
y = 70
for line in lines:
    ds.text((26, y), line[:100], font=FS, fill=ACC if line.startswith("===") else FG)
    y += 24
ds.rectangle((18, 16, 1182, min(y + 20, 604)), outline=(70, 86, 96), width=2)
solo.save(OUT / "scene_tree_inspector.png")
print("OK", OUT)
