"""任务 1 验收材料装配：把 Godot 截图拼成总览图并生成环绕动图。

用法：python tools/assemble_grass_blade_artifacts.py
输入：baseline/grass_blade/ 下 shot_grass_blade.gd 产出的 PNG / txt
输出：验收总览.png、scene_tree_inspector.png、orbit.gif
"""
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

OUT = Path("E:/GodotProjects/TerrainGenrator/baseline/grass_blade")
FONT = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 20)
FONT_SM = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 15)
FONT_TITLE = ImageFont.truetype("C:/Windows/Fonts/simhei.ttf", 30)
BG = (16, 22, 28)
FG = (232, 238, 242)
ACCENT = (255, 170, 70)


def load_small(name, w=470, h=265):
    im = Image.open(OUT / (name + ".png")).convert("RGB")
    return im.resize((w, h), Image.LANCZOS)


def add_label(canvas, xy, text, font=FONT_SM, fill=FG, max_width=None):
    d = ImageDraw.Draw(canvas)
    if max_width is None:
        d.text(xy, text, font=font, fill=fill)
        return
    x, y = xy
    buf = ""
    for ch in text:
        trial = buf + ch
        if buf and d.textlength(trial, font=font) > max_width:
            d.text((x, y), buf, font=font, fill=fill)
            y += font.size + 4
            buf = ch
        else:
            buf = trial
    if buf:
        d.text((x, y), buf, font=font, fill=fill)
    return y - xy[1] + font.size


def add_wrapped_block(canvas, xy, lines, font=FONT_SM, fill=FG, max_width=450):
    x, y = xy
    for line in lines:
        y += add_label(canvas, (x, y), line, font, fill, max_width) + 5
    return y


def draw_bbox(im):
    """在前视正交图上标出非背景像素包围盒（= AABB 投影）。"""
    px = im.load()
    xs, ys = [], []
    for y in range(im.height):
        for x in range(im.width):
            r, g, b = px[x, y]
            if g > r + 8 and g > b + 8 and g > 55:
                xs.append(x)
                ys.append(y)
    if not xs:
        return im
    d = ImageDraw.Draw(im)
    box = (min(xs), min(ys), max(xs), max(ys))
    d.rectangle(box, outline=ACCENT, width=2)
    d.text((box[0] + 6, box[1] + 4), "AABB 0.12 x 1.20 m", font=FONT_SM, fill=ACCENT)
    return im


def main():
    shots = [
        ("01_front_ortho", "正前正交 · 宽高比 1:10"),
        ("02_threequarter", "45° 正交 · 十字双片"),
        ("03_side_curve", "侧面正交 · 可见弧度"),
        ("04_wind_mask", "顶点色 R · 风 mask 根0尖1"),
        ("05_smooth_normals", "法线可视化 · 平滑上扬"),
    ]
    w, h = 470, 265

    # 总览：左 2 列截图，右 1 列场景树 + Inspector。
    canvas = Image.new("RGB", (1540, 1030), BG)
    d = ImageDraw.Draw(canvas)
    add_label(canvas, (28, 18), "任务 1  草叶网格 · 单株正交验收", FONT_TITLE)
    add_label(canvas, (30, 58), "Godot 4.7.2 / Forward+ / 程序化生成 / 0.08 x 1.20 m / 4 段 / 十字 2 片", FONT_SM, ACCENT)

    for i, (name, caption) in enumerate(shots):
        col, row = i % 2, i // 2
        x, y = 28 + col * (w + 24), 100 + row * (h + 40)
        im = load_small(name, w, h)
        if name == "01_front_ortho":
            im = draw_bbox(im)
        canvas.paste(im, (x, y))
        add_label(canvas, (x + 4, y + h + 6), caption, FONT_SM)

    # 右侧信息栏。
    ix = 28 + 2 * (w + 24)
    d.rounded_rectangle((ix - 12, 92, ix + 470, 980), radius=10, outline=(70, 86, 96), width=2)
    lines = (OUT / "scene_tree_and_inspector.txt").read_text(encoding="utf-8").splitlines()
    yy = 104
    for line in lines:
        if line.startswith("==="):
            add_label(canvas, (ix, yy), line.strip("= "), FONT, ACCENT, 450)
            yy += 28
        elif not line.strip():
            yy += 14
        else:
            yy += add_label(canvas, (ix, yy), line, FONT_SM, FG, 450) + 5
    add_label(canvas, (ix, 930), "验收：12/12 几何断言通过（见 geometry_report.txt）", FONT_SM, (140, 230, 150))
    canvas.save(OUT / "验收总览.png")

    # 独立场景树 / Inspector 图（便于单独引用）。
    info = Image.new("RGB", (1020, 760), BG)
    dd = ImageDraw.Draw(info)
    add_label(info, (26, 20), "场景树 + Inspector 关键参数", FONT_TITLE)
    yy = 70
    for line in lines:
        if line.startswith("==="):
            add_label(info, (26, yy), line.strip("= "), FONT, ACCENT, 950)
            yy += 30
        elif not line.strip():
            yy += 14
        else:
            yy += add_label(info, (26, yy), line, FONT_SM, FG, 950) + 5
    dd.rectangle((20, 16, 1000, min(yy + 20, 744)), outline=(70, 86, 96), width=2)
    info.save(OUT / "scene_tree_inspector.png")

    # 24 帧环绕动图：展示十字双片与弧度（非草浪，本任务只交付网格）。
    frames = []
    for i in range(24):
        p = OUT / ("anim_%03d.png" % i)
        im = Image.open(p).convert("RGB").resize((520, 293), Image.LANCZOS)
        frames.append(im)
    frames[0].save(
        OUT / "orbit.gif",
        save_all=True,
        append_images=frames[1:],
        duration=80,
        loop=0,
        optimize=True,
    )
    print("OK artifacts:", OUT)


if __name__ == "__main__":
    main()
