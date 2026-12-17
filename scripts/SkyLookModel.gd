class_name SkyLookModel
extends RefCounted
## 昼夜总控：太阳仰角 → 整包画面参数的**唯一公式**（纯函数）。
##
## 移植自 tennis/LookModel.gd。核心思想：不准备四张"时段贴图"，而是让一个标量
## （太阳仰角，度；负 = 地平线以下）穿过若干条 ramp 关键帧，派生出天空色、
## 太阳/月亮、光能、雾色、云的四色。加一张新地形零工作量，全区域同一套色。
##
## 关键帧的物理依据沿用参考项目：
##   +58° 正午  +8° 金色时刻（黄昏档锚点）  -4° 蓝调  -22° 深夜。
##
## 与地形生成器原有三档主题的关系：THEMES 的 day/dusk/night 是**锚点色**，
## 本模型把仰角映射成"离哪个锚点多近"，在锚点之间插值出连续的中间主题；
## 于是旧的 _apply_theme("day"/"dusk"/"night") 依旧给出逐位相同的颜色，
## 而新出现的 dawn / 蓝调 / 深夜是公式算出来的，不需要手填第四张表。

const ToonStyle = preload("res://scripts/ToonStyle.gd")

## 昼夜循环相位：日出 0 / 正午 0.25 / 日落 0.5 / 午夜 0.75。
const ELEV_MAX := 58.0       # 正午太阳高度角（循环振幅）
const NOON_ELEV := 58.0
const DUSK_ELEV := 8.0       # 地形生成器 dusk 锚点（不是参考项目的 3°）
const NIGHT_ELEV := -22.0
const ELEV_DAY := 10.0       # 高于此视为完全白天
const ELEV_NIGHT := -8.0     # 低于此视为完全夜

## 太阳方位：以地形生成器 day 档 sun_dir=(-0.84,0.32,-0.44) 为作者方位。
## 该向量 atan2(x,z)=atan2(-0.84,-0.44)≈-117.7°（即 242.3°），下面由它派生。
const AUTHORED_AZIMUTH := 242.3
const MOON_AZIMUTH_OFFSET := 180.0
const MOON_ELEV_MIN := 8.0
const MOON_ELEV_MAX := 32.0
const MOON_COLOR := Color("#BFD6FF")

## 云四色相对天空的偏移口径：与参考项目 LookModel.sample() 一致，
## 保证"天最橙的仰角"与"云最暖的仰角"在数学上是同一个点。
const CLOUD_LIGHT_LIFT := 0.10
const CLOUD_SHADOW_MIX := 0.38
const CLOUD_SHADOW_DARK := 0.12
const CLOUD_HAZE_MIX := 0.40

# ---- 标量 ramp（Vector2(x=仰角, y=值)）--------------------------------------
static var SUN_ENERGY := [
	Vector2(-22.0, 0.10), Vector2(-8.0, 0.22), Vector2(-3.0, 0.55),
	Vector2(0.0, 1.05), Vector2(8.0, 1.05), Vector2(20.0, 1.0),
	Vector2(58.0, 0.95),
]
static var AMBIENT := [
	Vector2(-22.0, 0.55), Vector2(-8.0, 0.70), Vector2(0.0, 0.92),
	Vector2(8.0, 1.0), Vector2(58.0, 1.0),
]
static var MOON := [
	Vector2(-22.0, 1.0), Vector2(-12.0, 0.92), Vector2(-6.0, 0.45),
	Vector2(-2.0, 0.0), Vector2(40.0, 0.0),
]
static var HALO := [
	Vector2(-12.0, 0.0), Vector2(-4.0, 0.35), Vector2(0.0, 1.0),
	Vector2(4.0, 1.15), Vector2(12.0, 0.70), Vector2(30.0, 0.35),
	Vector2(90.0, 0.22),
]
static var HAZE := [
	Vector2(-12.0, 0.10), Vector2(-4.0, 0.55), Vector2(0.0, 0.95),
	Vector2(4.0, 1.0), Vector2(12.0, 0.55), Vector2(30.0, 0.22),
	Vector2(90.0, 0.16),
]
static var RIM_ENERGY := [
	Vector2(-22.0, 0.40), Vector2(0.0, 0.34), Vector2(10.0, 0.28),
	Vector2(40.0, 0.26),
]
static var HORIZON_CURVE := [
	Vector2(-22.0, 0.55), Vector2(-4.0, 0.50), Vector2(8.0, 0.42),
	Vector2(58.0, 0.42),
]
static var HAZE_HEIGHT := [
	Vector2(-22.0, 0.22), Vector2(0.0, 0.16), Vector2(58.0, 0.13),
]
static var BANDS := [
	Vector2(-22.0, 7.0), Vector2(-4.0, 6.0), Vector2(8.0, 6.0),
	Vector2(58.0, 5.0),
]

## 主题锚点权重：day 在 +58°，dusk 在 +8°，night 在 -22°。
## 中间用平滑过渡：dusk↔day 跨 8..30°，night↔dusk 跨 -18..8°。
static var W_DAY := [
	Vector2(-22.0, 0.0), Vector2(8.0, 0.0), Vector2(30.0, 1.0),
	Vector2(90.0, 1.0),
]
static var W_NIGHT := [
	Vector2(-90.0, 1.0), Vector2(-22.0, 1.0), Vector2(-4.0, 0.0),
	Vector2(90.0, 0.0),
]


# ------------------------------------------------------------------ 曲线取样
static func ramp_float(ramp: Array, e: float) -> float:
	var n := ramp.size()
	if n == 0:
		return 0.0
	if e <= ramp[0].x:
		return ramp[0].y
	if e >= ramp[n - 1].x:
		return ramp[n - 1].y
	for i in range(n - 1):
		var a: float = ramp[i].x
		var b: float = ramp[i + 1].x
		if e >= a and e <= b:
			return lerpf(ramp[i].y, ramp[i + 1].y, (e - a) / maxf(b - a, 0.0001))
	return ramp[n - 1].y


## 日光量：0 = 全黑，1 = 正午（上限收到 30° 才到 1，黄昏云才不会糊成灰白）。
static func daylight_of(e: float) -> float:
	return smoothstep(-4.0, 30.0, clampf(e, -90.0, 90.0))


## 仰角 → 指向太阳的单位向量。与 DirectionalLight3D 的 (pitch=-elev, yaw=azimuth)
## 的 basis.z 同源；改一处必须改另一处，否则光晕和直射光会错开。
static func sun_dir_of(elevation: float, azimuth: float) -> Vector3:
	var e := deg_to_rad(elevation)
	var a := deg_to_rad(azimuth)
	return Vector3(cos(e) * sin(a), sin(e), cos(e) * cos(a)).normalized()


## 反解：指向光源的向量 → 直射光 rotation（pitch, yaw, 0）。
static func rot_of_dir(toward: Vector3) -> Vector3:
	var d := toward.normalized()
	var elev := rad_to_deg(asin(clampf(d.y, -1.0, 1.0)))
	var az := rad_to_deg(atan2(d.x, d.z))
	return Vector3(-elev, wrapf(az, 0.0, 360.0), 0.0)


## 昼夜循环相位 → 仰角。
static func elevation_for_phase(p: float) -> float:
	return ELEV_MAX * sin(TAU * clampf(p, 0.0, 1.0))


## 仰角 → 下午/夜里的相位（取日落之后那一支）。
static func phase_for_elevation(e: float) -> float:
	var s := clampf(e / ELEV_MAX, -1.0, 1.0)
	if e >= 0.0:
		return 0.5 - asin(s) / TAU
	return 0.5 + asin(-s) / TAU


## 锁定静态时段 → (仰角, 相位)。沿用地形生成器三档语义。
static func anchors_for_theme(name: String) -> Vector2:
	# 返回 (仰角, 相位)
	match name:
		"dusk":
			return Vector2(DUSK_ELEV, phase_for_elevation(DUSK_ELEV))
		"night":
			return Vector2(NIGHT_ELEV, 0.75)
		_:
			return Vector2(NOON_ELEV, 0.25)


# ------------------------------------------------------------------ 主采样
## 把仰角 + 相位合成一整包画面参数（纯函数）。
## 输出键兼容 ToonStyle.theme() 的契约，供 TerrainWorld 直接消费色板/水色/雾色；
## 同时附加天空着色器与云着色器需要的全部 uniform。
static func sample(elevation: float, phase: float = -1.0) -> Dictionary:
	var e := clampf(elevation, -90.0, 90.0)
	var ph := fmod(absf(phase), 1.0) if phase >= 0.0 else phase_for_elevation(e)
	var d := daylight_of(e)

	# ---- 三档锚点权重（归一化）----
	var wd := ramp_float(W_DAY, e)
	var wn := ramp_float(W_NIGHT, e)
	var wdusk := clampf(1.0 - wd - wn, 0.0, 1.0)
	var total := wd + wdusk + wn
	if total > 0.0001:
		wd /= total
		wdusk /= total
		wn /= total

	# ---- 天空/水/雾/光色：三档锚点色按权重插（显示空间，保住黄昏色相）----
	# P8：锚点必须直读静态 THEMES，不能走 ToonStyle.theme()——后者在昼夜循环
	# 中间态会返回 live_bundle，day/dusk/night 三个锚点被折叠成同一包，插值
	# 全部失真；且 live 包里的 pal 行已经是 Color，palette_texture 再按 HTML
	# 字符串解析会刷 "Invalid color code"。静态锚点让 sample() 恢复纯函数语义。
	var td: Dictionary = ToonStyle.THEMES["day"]
	var tk: Dictionary = ToonStyle.THEMES["dusk"]
	var tn: Dictionary = ToonStyle.THEMES["night"]
	var out := {}
	for key: String in ["sky_top", "sky_mid", "sky_low", "cloud", "cloud_dark",
			"water_shallow", "water_mid", "water_deep", "foam", "glitter",
			"fog", "sun_color", "ambient"]:
		out[key] = _mix3(td[key], tk[key], tn[key], wd, wdusk, wn)
	# 色板 LUT（6 群系 × 3 阶）：同样插值，地形/装饰随昼夜连续换色。
	var pal: Array = []
	for b in range(ToonStyle.BIOMES.size()):
		var row: Array = []
		for r in range(3):
			var cd: Color = Color.html(str((td["pal"][b] as Array)[r]))
			var ck: Color = Color.html(str((tk["pal"][b] as Array)[r]))
			var cn: Color = Color.html(str((tn["pal"][b] as Array)[r]))
			row.append(_mix3(cd, ck, cn, wd, wdusk, wn))
		pal.append(row)
	out["pal"] = pal
	out["label"] = _label_for(wd, wdusk, wn, e)

	# ---- 天体：太阳/月亮/星图共用一根天轴 ----
	# 作者方位是"日落那一刻"的方位；全天太阳方位 = 作者方位 + 360°·(phase-0.5)。
	var sky_rot := TAU * (ph - 0.5)
	var sun_az := wrapf(AUTHORED_AZIMUTH + rad_to_deg(sky_rot), 0.0, 360.0)
	var moon_az := wrapf(sun_az + MOON_AZIMUTH_OFFSET, 0.0, 360.0)
	var moon_elev := clampf(-e, MOON_ELEV_MIN, MOON_ELEV_MAX)
	var moon_dir := sun_dir_of(moon_elev, moon_az)
	var moon_k := ramp_float(MOON, e)
	var sun_dir_v := sun_dir_of(e, sun_az)
	# 直射光白天来自太阳、夜里来自月亮；同一包派生，云边/轮廓/装饰高光不错位。
	# P8：不能在暮光时分直接用 sun_dir.lerp(moon_dir) —— 两者近乎反向，
	# 线性插值会穿过零向量，光向在一步内翻转近 180°（夜/月色来回跳的观感来源）。
	# 改为分别插仰角与方位角：太阳方向沿地平线扫半圈到月亮方向，全程单位向量连续。
	var light_elev := lerpf(e, moon_elev, moon_k)
	var light_az := wrapf(sun_az + MOON_AZIMUTH_OFFSET * moon_k, 0.0, 360.0)
	var light_dir := sun_dir_of(light_elev, light_az)

	# 光能直接用三档锚点的手填值插值：day=1.0 / dusk=1.05 / night=0.85，
	# 静态档（权重为 1 的那一档）逐位等于旧主题，回归截图不变。
	out["sun_energy"] = float(td["sun_energy"]) * wd \
		+ float(tk["sun_energy"]) * wdusk + float(tn["sun_energy"]) * wn
	# 环境色是 Color（由色板键给出），这里只给能量倍率。
	out["ambient_energy"] = ramp_float(AMBIENT, e)
	out["sun_dir"] = light_dir   # 直射光方向（白天太阳 / 夜里月亮），地形·装饰·草共用
	out["light_dir"] = light_dir # 显式别名，避免消费方误用 sun_dir_visual
	out["sun_rot"] = rot_of_dir(light_dir)
	out["sun_dir_visual"] = sun_dir_v   # 天空里那颗发光体（白天太阳）
	out["moon_dir"] = moon_dir
	out["moon"] = moon_k
	out["stars"] = clampf((-e - 2.0) / 12.0, 0.0, 1.0) * 0.9
	out["star_rot"] = sky_rot
	out["halo"] = ramp_float(HALO, e)
	out["haze"] = ramp_float(HAZE, e)
	var sky_low_mix: Color = _mix3(td["sky_low"], tk["sky_low"], tn["sky_low"],
			wd, wdusk, wn)
	out["haze_color"] = sky_low_mix.lerp(out["sun_color"], 0.35)
	# 空间着色器雾色 = 天空地平线实际颜色（sky_low 与贴地雾带按 haze 混合），
	# 远景地形/水面/草在 fog_far 处正好融进地平线，不再出现蓝灰/暖白的硬边。
	out["fog"] = _mix_srgb(sky_low_mix, out["haze_color"], clampf(float(out["haze"]), 0.0, 1.0))
	out["rim_dir"] = light_dir
	out["rim_energy"] = ramp_float(RIM_ENERGY, e)
	out["horizon_curve"] = ramp_float(HORIZON_CURVE, e)
	out["haze_height"] = ramp_float(HAZE_HEIGHT, e)
	out["bands"] = ramp_float(BANDS, e)
	out["band_soft"] = 0.07
	out["daylight"] = d
	out["elevation"] = e
	out["phase"] = ph

	# ---- 云四色：必须在天空/夜场定型之后派生，自动继承上面全部插值 ----
	var hzc: Color = out["sky_low"]
	var topc: Color = out["sky_top"]
	out["cloud_light"] = hzc.lightened(CLOUD_LIGHT_LIFT)
	out["cloud_shadow"] = hzc.lerp(topc, CLOUD_SHADOW_MIX).darkened(CLOUD_SHADOW_DARK)
	out["cloud_haze"] = out["fog"].lerp(hzc, CLOUD_HAZE_MIX)
	out["cloud_rim"] = out["sun_color"].lerp(MOON_COLOR, moon_k * 0.55)
	out["cloud_rim_energy"] = clampf(float(out["rim_energy"]) * 1.6, 0.0, 1.0)
	return out


static func _mix_srgb(a: Color, b: Color, t: float) -> Color:
	var k: float = clampf(t, 0.0, 1.0)
	return Color(
		pow(pow(maxf(a.r, 0.0), 2.2) * (1.0 - k) + pow(maxf(b.r, 0.0), 2.2) * k, 1.0 / 2.2),
		pow(pow(maxf(a.g, 0.0), 2.2) * (1.0 - k) + pow(maxf(b.g, 0.0), 2.2) * k, 1.0 / 2.2),
		pow(pow(maxf(a.b, 0.0), 2.2) * (1.0 - k) + pow(maxf(b.b, 0.0), 2.2) * k, 1.0 / 2.2),
		1.0)


static func _mix3(a, b, c, wa: float, wb: float, wc: float):
	if a is Color:
		return Color(
			a.r * wa + b.r * wb + c.r * wc,
			a.g * wa + b.g * wb + c.g * wc,
			a.b * wa + b.b * wb + c.b * wc,
			1.0)
	return float(a) * wa + float(b) * wb + float(c) * wc


static func _label_for(wd: float, wk: float, wn: float, e: float) -> String:
	if wn > 0.55:
		return "深夜 · 月蓝"
	if wk > 0.55:
		return "黄昏 · 琥珀" if e >= 0.0 else "蓝调 · 暮色"
	if wd > 0.55:
		return "白昼 · 暖阳"
	return "破晓 · 微光" if e < DUSK_ELEV else "晨昏过渡"
