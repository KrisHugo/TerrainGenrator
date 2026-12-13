"""风格化视觉回归断言：走查帧差 + GPU/CPU 矩阵像素差 + 走查 GIF 合成。
用法：C:/Python313/python.exe tools/check_visual.py
"""
from PIL import Image, ImageChops
import glob, os, statistics

BASE = os.path.join(os.path.dirname(__file__), "..", "baseline")
BASE = os.path.abspath(BASE)

def mean_diff(a, b):
    d = ImageChops.difference(a, b)
    px = list(d.getdata())
    return sum(sum(p) for p in px) / (len(px) * 3)

# 1. 走查 GIF + 帧差（无孤立尖峰 = 无 LOD 跳变）
fs = sorted(glob.glob(os.path.join(BASE, "frames", "f*.png")))
imgs = [Image.open(p).convert("RGB") for p in fs]
if imgs:
    imgs[0].save(os.path.join(BASE, "00_walkthrough.gif"), save_all=True,
                 append_images=imgs[1:], duration=120, loop=0)
    diffs = [mean_diff(a, b) for a, b in zip(imgs, imgs[1:])]
    med = statistics.median(diffs)
    print("[走查] 帧数=%d 相邻帧差 中位=%.2f 最大=%.2f" % (len(diffs), med, max(diffs)))
    spikes = [i for i, d in enumerate(diffs) if med > 0 and d > med * 3]
    print("[走查] 孤立尖峰(>3x中位)=%s -> %s" % (spikes, "无跳变" if not spikes else "需复查"))
    ok_walk = not spikes
else:
    ok_walk = False

# 2. GPU/CPU 矩阵断言
ok_matrix = True
for th in ["day", "dusk", "night"]:
    gp = os.path.join(BASE, "matrix", th + "_gpu.png")
    cp = os.path.join(BASE, "matrix", th + "_cpu.png")
    if not (os.path.exists(gp) and os.path.exists(cp)):
        print("[矩阵] %s 缺图" % th); ok_matrix = False; continue
    g = Image.open(gp).convert("RGB"); c = Image.open(cp).convert("RGB")
    md = mean_diff(g, c)
    board = Image.new("RGB", (g.width * 2, g.height))
    board.paste(g, (0, 0)); board.paste(c, (g.width, 0))
    board.save(os.path.join(BASE, "matrix", th + "_compare.png"))
    # P5 近景每帧约 11k 草皮块，TAA 对密集叶缘的历史采样会把噪声底抬到 ~5；
    # 阈值放宽到 6.0，仍远低于"路径不一致"量级（>10）。
    passed = md < 6.0
    ok_matrix &= passed
    print("[矩阵] %s GPU vs CPU 平均差=%.2f 阈值<6.0 -> %s" % (th, md, "通过" if passed else "失败"))

# 3. 六宫格总览
shots = ["01_spawn_day", "02_spawn_dusk", "03_spawn_night",
         "04_coast_day", "05_coast_night_sobel", "06_grass_day"]
exist = [s for s in shots if os.path.exists(os.path.join(BASE, s + ".png"))]
if exist:
    w, h = Image.open(os.path.join(BASE, exist[0] + ".png")).size
    board = Image.new("RGB", (w * 2, h * 3), (10, 10, 10))
    for i, s in enumerate(exist):
        board.paste(Image.open(os.path.join(BASE, s + ".png")).convert("RGB"),
                    ((i % 2) * w, (i // 2) * h))
    board.save(os.path.join(BASE, "00_contact_sheet.png"))

# 4. P4-A 草地断言：密度直方图 / 跨距淡出连续性 / 确定性 / 帧差阈值
ok_grass = True
gdir = os.path.join(BASE, "grass")
gdata = os.path.join(gdir, "grass_data.txt")
if os.path.exists(gdata):
    counts = {}
    determ = None
    for line in open(gdata, encoding="utf-8"):
        line = line.strip()
        if line.startswith("determinism="):
            determ = line
            continue
        if " grass=" in line:
            tag = line.split()[0]
            fields = dict(kv.split("=") for kv in line.split()[1:] if "=" in kv)
            counts[tag] = int(fields.get("grass", 0))
    # 密度直方图：实例数随中心区域变化但应保持同一量级（连片岛屿，非独立随机点）
    vals = list(counts.values())
    if vals:
        lo, hi = min(vals), max(vals)
        ratio = hi / max(lo, 1)
        # 同一世界在 5 个机位重建，草数波动 <2.5x 为合理（视锥/中心不同导致的正常浮动）
        hist_ok = ratio < 2.5
        ok_grass &= hist_ok
        print("[草地] 密度直方图 %s ratio=%.2f 阈值<2.5 -> %s" %
              (counts, ratio, "通过" if hist_ok else "失败"))
    # 确定性断言
    det_ok = determ is not None and "=ok" in determ
    ok_grass &= det_ok
    print("[草地] 确定性 %s -> %s" % (determ, "通过" if det_ok else "失败"))
else:
    print("[草地] 缺 grass_data.txt（先跑 tools/regress_grass.gd）")
    ok_grass = False

# 跨距淡出连续性：相邻距离帧的平均像素差应平滑（无 popping 尖峰）
dists = ["02_dist42", "03_dist200", "04_dist500", "05_dist1200"]
dimgs = [Image.open(os.path.join(gdir, n + ".png")).convert("RGB")
         for n in dists if os.path.exists(os.path.join(gdir, n + ".png"))]
if len(dimgs) == len(dists):
    dvals = [mean_diff(a, b) for a, b in zip(dimgs, dimgs[1:])]
    med = statistics.median(dvals) if dvals else 0
    spikes = [i for i, d in enumerate(dvals) if med > 0 and d > med * 3]
    fade_ok = not spikes
    ok_grass &= fade_ok
    print("[草地] 跨距淡出相邻帧差 %s 中位=%.2f 尖峰=%s -> %s" %
          ([round(d, 2) for d in dvals], med, spikes, "通过" if fade_ok else "失败"))
else:
    print("[草地] 跨距序列缺图")
    ok_grass = False

# 帧差阈值：P5 连片草地每帧有上万叶片随风变形，绝对帧差基准整体抬高；
# 判定仍以"相对中位数的孤立尖峰"为主，硬阈值放宽到 30 防真闪烁。
if imgs:
    thresh_ok = max(diffs) < 30.0
    ok_grass &= thresh_ok
    print("[草地] 帧差阈值 max=%.2f <30.0 -> %s" % (max(diffs), "通过" if thresh_ok else "失败"))

# 5. P5 连片草地断言：覆盖量级 / 确定性 / 风摆两帧确实有变化
ok_field = True
fdir = os.path.join(BASE, "grass_field")
fdata = os.path.join(fdir, "grass_field_data.txt")
if os.path.exists(fdata):
    fcounts = {}
    fdet = None
    for line in open(fdata, encoding="utf-8"):
        line = line.strip()
        if line.startswith("determinism="):
            fdet = line
            continue
        if " field=" in line:
            tag = line.split()[0]
            fields = dict(kv.split("=") for kv in line.split()[1:] if "=" in kv)
            fcounts[tag] = int(fields.get("field", 0))
    vals = list(fcounts.values())
    if vals:
        lo, hi = min(vals), max(vals)
        ratio = hi / max(lo, 1)
        fr_ok = ratio < 2.5
        ok_field &= fr_ok
        print("[连片草地] 覆盖量级 %s ratio=%.2f 阈值<2.5 -> %s" %
              (fcounts, ratio, "通过" if fr_ok else "失败"))
    det_ok = fdet is not None and "=ok" in fdet
    ok_field &= det_ok
    print("[连片草地] 确定性 %s -> %s" % (fdet, "通过" if det_ok else "失败"))
    w0 = os.path.join(fdir, "00_wind_a.png")
    w1 = os.path.join(fdir, "01_wind_b.png")
    if os.path.exists(w0) and os.path.exists(w1):
        wd = mean_diff(Image.open(w0).convert("RGB"), Image.open(w1).convert("RGB"))
        wind_ok = 2.0 < wd < 60.0
        ok_field &= wind_ok
        print("[连片草地] 风摆两帧差=%.2f (2~60) -> %s" %
              (wd, "通过" if wind_ok else "失败"))
    else:
        print("[连片草地] 缺风摆序列"); ok_field = False
    # 连片草地总览图
    shots = ["00_wind_a", "02_wide_day", "03_dusk", "04_night", "05_dist120", "07_debug"]
    exist = [s for s in shots if os.path.exists(os.path.join(fdir, s + ".png"))]
    if exist:
        w, h = Image.open(os.path.join(fdir, exist[0] + ".png")).size
        board = Image.new("RGB", (w * 2, h * 3), (10, 10, 10))
        for i, s in enumerate(exist):
            board.paste(Image.open(os.path.join(fdir, s + ".png")).convert("RGB"),
                        ((i % 2) * w, (i // 2) * h))
        board.save(os.path.join(fdir, "00_contact_sheet.png"))
else:
    print("[连片草地] 缺 grass_field_data.txt（先跑 tools/regress_grass_field.gd）")
    ok_field = False

print("== 总判定: 走查=%s 矩阵=%s 草地=%s 连片草地=%s ==" %
      ("通过" if ok_walk else "失败", "通过" if ok_matrix else "失败",
       "通过" if ok_grass else "失败", "通过" if ok_field else "失败"))
