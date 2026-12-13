"""任务 5 验收材料装配：日落总览图 + 场景树/Inspector。"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

OUT = Path("E:/GodotProjects/TerrainGenrator/baseline/grass_atmosphere")
FS = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 16)
FT = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 30)
BG = (16, 22, 28)
FG = (232, 238, 242)
ACC = (255, 170, 70)

report = (OUT / "atmosphere_report.txt").read_text(encoding="utf-8")
lines = report.strip().splitlines()
info = [l for l in lines if l.strip()]

W = 1500
canvas = Image.new("RGB", (W, 900), BG)
d = ImageDraw.Draw(canvas)
d.text((28, 18), "任务 5  氛围配套 · 日落草海 Forward+ 验收", font=FT, fill=FG)
d.text((30, 60), "复用现有 SkyLookModel 黄昏档 + toon_sky · Glow + ACES + 饱和度 · 草关实时阴影", font=FS, fill=ACC)
p = OUT / "01_sunset_sea.png"
if p.exists():
    im = Image.open(p).convert("RGB").resize((1100, 620), Image.LANCZOS)
    canvas.paste(im, (28, 96))
    d.text((30, 722), "日落草海：暖黄雾霭 + 草尖透光 + 天空同一包太阳方向", font=FS, fill=FG)
d.rounded_rectangle((28, 752, W - 28, 884), radius=10, outline=(70, 86, 96), width=2)
y = 764
for line in info[:8]:
    d.text((44, y), line[:70], font=FS, fill=ACC if line.startswith("===") else FG)
    y += 22
canvas.save(OUT / "验收总览.png")

solo = Image.new("RGB", (1200, 560), BG)
ds = ImageDraw.Draw(solo)
ds.text((26, 20), "场景树 + Inspector 关键参数（任务 5）", font=FT, fill=FG)
y = 70
for line in info:
    ds.text((26, y), line, font=FS, fill=ACC if line.startswith("===") else FG)
    y += 24
ds.rectangle((18, 16, 1182, min(y + 20, 544)), outline=(70, 86, 96), width=2)
solo.save(OUT / "scene_tree_inspector.png")
print("OK", OUT)
