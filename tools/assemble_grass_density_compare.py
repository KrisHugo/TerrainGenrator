from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

OUT = Path("E:/GodotProjects/TerrainGenrator/baseline/grass_density_compare")

def font(size, bold=False):
    for p in (r"C:\Windows\Fonts\msyhbd.ttc" if bold else r"C:\Windows\Fonts\msyh.ttc",
              r"C:\Windows\Fonts\simhei.ttf", r"C:\Windows\Fonts\arial.ttf"):
        try:
            return ImageFont.truetype(p, size)
        except Exception:
            pass
    return ImageFont.load_default()

FT, FS, FX = font(30, True), font(18), font(15)
BG, FG, ACC = (18, 22, 26), (232, 238, 242), (255, 196, 92)

shots = [
    ("01_current_100.png", "现状：1.0m 宽片 · 100% 密度"),
    ("02_current_050.png", "现状：1.0m 宽片 · 50% 密度"),
    ("03_current_025.png", "现状：1.0m 宽片 · 25% 密度"),
    ("04_l1blade_100.png", "L1 草叶：0.08×1.2m · 100% 密度"),
    ("05_l1blade_050.png", "L1 草叶：0.08×1.2m · 50% 密度"),
    ("06_l1blade_025.png", "L1 草叶：0.08×1.2m · 25% 密度"),
]

W, H = 700, 394
canvas = Image.new("RGB", (2220, 950), BG)
d = ImageDraw.Draw(canvas)
d.text((28, 16), "草叶宽度 × 密度 对照（同机位 / Forward+）", font=FT, fill=FG)
d.text((30, 56), "上排 = 当前 _tier_mesh 自造 1.0m 宽片；下排 = L1 GrassBladeMesh 0.08×1.2m 真草叶", font=FS, fill=ACC)

for i, (name, cap) in enumerate(shots):
    p = OUT / name
    if not p.exists():
        print("MISSING", name)
        continue
    im = Image.open(p).convert("RGB").resize((W, H), Image.LANCZOS)
    x = 28 + (i % 3) * 728
    y = 92 + (i // 3) * 420
    canvas.paste(im, (x, y))
    d.text((x + 2, y + H + 6), cap, font=FS, fill=FG)

d.text((30, 936), "注：密度档仅用于肉眼对照，未修改任何默认值；抽稀按世界格 hash 均匀打散，不产生成片空洞。", font=FX, fill=(150, 166, 178))
canvas.save(OUT / "密度叶宽对照.png")
print("saved", OUT / "密度叶宽对照.png")
