class_name TerrainKernel
extends RefCounted
## v32 内核的 GDScript 端口：H(seed, x, z) 是全局坐标的纯函数。
## 坐标 x/z 单位为「格」，CELL_M = 4.0 米/格；高度单位为米。
## 与 Python 版 terrain_v32_kernel.py 逐式对应，不读邻居、不读全局、
## 不依赖调用顺序 —— 因此任意位置采样接缝恒为 0。

const CELL_M: float = 4.0
const SEA: float = 0.0

const P: Dictionary = {
	# 域扭曲
	"warp_amp": 420.0, "warp_l": 6000.0,
	"fbm_rot": 0.75,
	# ── 极低频大陆骨架（mega）：几十~上百公里尺度 ──
	# 这是整个地形的最低频层：决定哪里是绵延的大陆山脉、哪里是巨大的深海盆地。
	# 单位均为「格」(CELL_M=4m)：mega_l=24000格 = 96km；meso_l=3200格 = 12.8km。
	"mega_l": 24000.0, "mega_oct": 2, "mega_amp": 900.0,
	"mega_contrast": 1.9,      # fbm→[-1,1] 的对比拉伸
	"mega_cont": 0.70,         # 骨架对海陆判定的偏置：形成整块大陆 / 连绵深海
	"mega_ridge": 0.70,        # 骨架隆升带对山脉 mask 的增强（造山主导）
	"mega_trench": 0.60,       # 骨架沉降带对海沟的加深
	# ── 中频调制（meso）：十几公里尺度的群岛与大陆内部地形差 ──
	"meso_l": 3200.0, "meso_oct": 2, "meso_amp": 240.0,
	"meso_contrast": 1.7, "meso_cont": 0.20,
	# 海陆
	"cont_l": 6000.0, "cont_oct": 5, "cont_amp": 780.0, "land_edge": 0.28,
	# 向量气候
	"temp_l": 6800.0, "temp_oct": 3, "temp_off": [11.3, 47.1],
	"moist_l": 4800.0, "moist_oct": 3, "moist_off": [71.7, 3.9],
	"climate_grad_scale": 1.5,
	# 群系锚点 (名称, T, M, 编号, 先验权重)
	"biome_anchors": [
		["snow", 0.36, 0.62, 4, 1.8],
		["forest", 0.45, 0.75, 2, 1.0],
		["desert", 0.82, 0.20, 3, 1.0],
		["grass", 0.52, 0.45, 1, 1.0],
	],
	"biome_eps_calm": 0.40, "biome_eps_sharp": 0.05,
	"biome_snow_h": 1200.0, "biome_snow_soft": 400.0,
	# 雪线以上强制积雪：旧版 snow 只是先验权重，4000m 高峰归一化后仍只有
	# ~40% 雪色、被草地稀释成绿丘。现在按高度硬门控覆盖，雪山才看得出来。
	"snow_gate_h": 1500.0, "snow_gate_soft": 700.0,
	"rock_slope_start": 0.12, "rock_slope_full": 0.35,
	# 陆地构筑
	"hill_l": 1600.0, "hill_oct": 4, "hill_amp": 85.0,
	"mtn_l": 3600.0, "mtn_amp": 1400.0,
	"mtn_bands": [[1.0, 0.55, 4], [2.2, 0.30, 3], [4.8, 0.15, 2]],
	"mtn_comp": 0.85,
	"mtn_mask_l": 9000.0, "mtn_mask_oct": 3,
	# 门控放宽：骨架隆升带才是造山主导，气候只做微调，不再把山脉压成小鼓包
	"mtn_hot": 0.85, "mtn_dry": 0.20, "mtn_soft": 0.28,
	# 造山带：mega 隆升带直接抬升成绵延山脉，不再被气候门控连乘压制
	"orogeny_amp": 1600.0, "orogeny_ridge": 700.0,
	# 海底构筑
	"trench_l": 2800.0, "trench_amp": 520.0,
	"trench_bands": [[1.0, 0.55, 4], [2.2, 0.30, 3], [4.8, 0.15, 2]],
	"trench_comp": 0.85,
	# IQ 梯度阻尼蚀刻
	"erode_l": 1600.0, "erode_oct": 12, "erode_lac": 2.0,
	"erode_gain": 0.55, "erode_damp": 0.70, "erode_rot": 0.41,
	"erode_amp": 240.0,
	"erode_hot": 0.68, "erode_dry": 0.38, "erode_soft": 0.30,
	# 高台
	"plat_l": 2200.0, "plat_oct": 3, "plat_thr": 0.56,
	"plat_width": 0.14, "plat_amp": 130.0,
	"plat_cool": 0.42, "plat_wet": 0.62, "plat_soft": 0.30,
	# 细节
	"detail_l": 380.0, "detail_oct": 2, "detail_amp": 22.0,
	# 纯函数水道
	"river_on": true,
	"river_l": 2200.0, "river_oct": 4,
	"river_lo": 0.38, "river_w": 0.10, "river_amp": 26.0,
	"river_warp_l": 5000.0, "river_warp_amp": 900.0,
	"river_dry": 0.40, "river_soft": 0.25,
	"river_ceil": 340.0, "river_soft_h": 160.0, "river_floor": 6.0,
	# 群系显示门控
	"snow_h": 560.0, "snow_temp": 0.32, "desert_moist": 0.30,
	"forest_temp": 0.70, "forest_moist": 0.60,
}

const BIOME_RGB: Dictionary = {
	"ocean": [28, 72, 116], "grass": [104, 142, 72],
	"forest": [48, 104, 56], "desert": [198, 176, 104],
	"snow": [236, 240, 246], "rock": [134, 128, 122],
}

const TIER_COL: Array = [
	[80, 150, 210], [90, 170, 130], [220, 180, 80],
	[210, 110, 80], [150, 110, 180],
]


static func params_with(overrides: Dictionary) -> Dictionary:
	var p: Dictionary = P.duplicate(true)
	for k in overrides.keys():
		p[k] = overrides[k]
	return p


static func ss(t: float) -> float:
	t = clampf(t, 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)


static func hash2(ix: int, iz: int, seed: int) -> float:
	var h: int = (ix * 374761393 + iz * 668265263 + seed * 1442695041) & 0xFFFFFFFF
	h = ((h ^ (h >> 13)) * 1274126177) & 0xFFFFFFFF
	return float((h ^ (h >> 16)) & 0xFFFFFFFF) / 4294967295.0


static func fade(t: float) -> float:
	return t * t * t * (t * (t * 6.0 - 15.0) + 10.0)


static func dfade(t: float) -> float:
	return 30.0 * t * t * (t * (t - 2.0) + 1.0)


static func value_noise(x: float, z: float, seed: int) -> float:
	var ix: int = floori(x)
	var iz: int = floori(z)
	var fx: float = x - float(ix)
	var fz: float = z - float(iz)
	var a: float = hash2(ix, iz, seed)
	var b: float = hash2(ix + 1, iz, seed)
	var c: float = hash2(ix, iz + 1, seed)
	var d: float = hash2(ix + 1, iz + 1, seed)
	var u: float = fade(fx)
	var v: float = fade(fz)
	return (a + (b - a) * u) * (1.0 - v) + (c + (d - c) * u) * v


static func fbm(x: float, z: float, seed: int, octaves: int,
		gain: float = 0.5, lac: float = 2.0, rot: Variant = null,
		p: Dictionary = P) -> float:
	var r: float = float(p["fbm_rot"]) if rot == null else float(rot)
	var amp: float = 1.0
	var total: float = 0.0
	var norm: float = 0.0
	var qx: float = x
	var qz: float = z
	var ca: float = cos(r)
	var sa: float = sin(r)
	for i in range(octaves):
		total += value_noise(qx, qz, seed + i * 1013) * amp
		norm += amp
		amp *= gain
		var nx: float = (ca * qx - sa * qz) * lac
		var nz: float = (sa * qx + ca * qz) * lac
		qx = nx
		qz = nz
	return total / norm


static func ridged_fbm(x: float, z: float, seed: int, octaves: int,
		gain: float = 0.55, lac: float = 2.1, rot: Variant = null,
		p: Dictionary = P) -> float:
	var r: float = float(p["fbm_rot"]) if rot == null else float(rot)
	var amp: float = 1.0
	var total: float = 0.0
	var norm: float = 0.0
	var qx: float = x
	var qz: float = z
	var ca: float = cos(r)
	var sa: float = sin(r)
	for i in range(octaves):
		var n: float = value_noise(qx, qz, seed + i * 3571)
		var rv: float = 1.0 - absf(n * 2.0 - 1.0)
		total += rv * rv * amp
		norm += amp
		amp *= gain
		var nx: float = (ca * qx - sa * qz) * lac
		var nz: float = (sa * qx + ca * qz) * lac
		qx = nx
		qz = nz
	return total / norm


static func incremental_fbm(x: float, z: float, seed: int,
		bands: Array, comp: float, p: Dictionary = P) -> float:
	var total: float = 0.0
	var wsum: float = 0.0
	for j in range(bands.size()):
		var band: Array = bands[j]
		var weight: float = float(band[1])
		total += weight * fbm(x * float(band[0]), z * float(band[0]),
				seed + j * 17, int(band[2]), 0.5, 2.0, null, p)
		wsum += weight
	return (total / wsum) * comp


static func noised(x: float, z: float, seed: int) -> Array:
	var ix: int = floori(x)
	var iz: int = floori(z)
	var fx: float = x - float(ix)
	var fz: float = z - float(iz)
	var a: float = hash2(ix, iz, seed)
	var b: float = hash2(ix + 1, iz, seed)
	var c: float = hash2(ix, iz + 1, seed)
	var d: float = hash2(ix + 1, iz + 1, seed)
	var u: float = fade(fx)
	var v: float = fade(fz)
	var du: float = dfade(fx)
	var dv: float = dfade(fz)
	var n: float = (a + (b - a) * u) * (1.0 - v) + (c + (d - c) * u) * v
	var nx: float = du * ((b - a) * (1.0 - v) + (d - c) * v)
	var nz: float = dv * ((c - a) * (1.0 - u) + (d - b) * u)
	return [n, nx, nz]


static func fbm_d(x: float, z: float, seed: int, octaves: int,
		p: Dictionary = P) -> Array:
	var amp: float = 1.0
	var freq: float = 1.0
	var total: float = 0.0
	var norm: float = 0.0
	var dx: float = 0.0
	var dz: float = 0.0
	for i in range(octaves):
		var r: Array = noised(x * freq, z * freq, seed + i * 1013)
		total += float(r[0]) * amp
		dx += float(r[1]) * amp * freq
		dz += float(r[2]) * amp * freq
		norm += amp
		amp *= 0.5
		freq *= 2.0
	return [total / norm, dx / norm, dz / norm]


static func warp(seed: int, x: float, z: float, p: Dictionary = P) -> Vector2:
	var a: float = float(p["warp_amp"])
	var l: float = float(p["warp_l"])
	var qx: float = x + a * 2.0 * (fbm(x / l, z / l, seed + 101, 2, 0.5, 2.0, null, p) - 0.5)
	var qz: float = z + a * 2.0 * (fbm(x / l + 7.3, z / l - 3.1, seed + 102, 2, 0.5, 2.0, null, p) - 0.5)
	return Vector2(qx, qz)


static func continent(seed: int, x: float, z: float, p: Dictionary = P) -> float:
	return fbm(x / float(p["cont_l"]), z / float(p["cont_l"]),
			seed + 201, int(p["cont_oct"]), 0.5, 2.0, null, p) * 2.0 - 1.0


## 把 fbm 的 [0,1] 输出按 contrast 拉伸到 [-1,1]，用于低频骨架/中频调制。
## 仍是纯函数：同坐标必得同值，不破坏 LOD 接缝。
static func signed_field(seed: int, x: float, z: float, l: float, oct: int,
		contrast: float, seed_off: int, rot: float, p: Dictionary = P) -> float:
	var n: float = fbm(x / l, z / l, seed + seed_off, oct, 0.5, 2.0, rot, p)
	return clampf((n - 0.5) * 2.0 * contrast, -1.0, 1.0)


## 极低频大陆骨架：正值=大陆隆升带（山脉绵延），负值=深海盆地。
static func mega(seed: int, x: float, z: float, p: Dictionary = P) -> float:
	return signed_field(seed, x, z, float(p["mega_l"]), int(p["mega_oct"]),
			float(p["mega_contrast"]), 901, 0.83, p)


## 中频调制：十几公里尺度的群岛与大陆内部地形差。
static func meso(seed: int, x: float, z: float, p: Dictionary = P) -> float:
	return signed_field(seed, x, z, float(p["meso_l"]), int(p["meso_oct"]),
			float(p["meso_contrast"]), 902, 0.61, p)


static func climate(seed: int, x: float, z: float, p: Dictionary = P) -> Array:
	var to: Array = p["temp_off"]
	var mo: Array = p["moist_off"]
	var tl: float = float(p["temp_l"])
	var ml: float = float(p["moist_l"])
	var rT: Array = fbm_d(x / tl + float(to[0]), z / tl + float(to[1]),
			seed + 301, int(p["temp_oct"]), p)
	var rM: Array = fbm_d(x / ml + float(mo[0]), z / ml + float(mo[1]),
			seed + 302, int(p["moist_oct"]), p)
	var st: float = 1.0 / tl
	var sm: float = 1.0 / ml
	return [rT[0], rM[0], float(rT[1]) * st, float(rT[2]) * st,
			float(rM[1]) * sm, float(rM[2]) * sm]


static func erosion_shape(seed: int, x: float, z: float, p: Dictionary = P) -> float:
	var a: float = 0.0
	var b: float = 1.0
	var norm: float = 0.0
	var gx: float = 0.0
	var gz: float = 0.0
	var inv_l: float = 1.0 / float(p["erode_l"])
	var qx: float = x * inv_l
	var qz: float = z * inv_l
	var ca: float = cos(float(p["erode_rot"]))
	var sa: float = sin(float(p["erode_rot"]))
	var lac: float = float(p["erode_lac"])
	var damp: float = float(p["erode_damp"])
	for i in range(int(p["erode_oct"])):
		var r: Array = noised(qx, qz, seed + 1301 * i)
		var dx: float = float(r[1])
		var dz: float = float(r[2])
		gx += dx
		gz += dz
		a += b * (2.0 * float(r[0]) - 1.0) / (1.0 + damp * (gx * gx + gz * gz))
		norm += b
		b *= float(p["erode_gain"])
		var nx: float = (ca * qx - sa * qz) * lac
		var nz: float = (sa * qx + ca * qz) * lac
		qx = nx
		qz = nz
	return a / norm


static func plateau(seed: int, x: float, z: float, p: Dictionary = P) -> float:
	var pl: float = float(p["plat_l"])
	var n: float = fbm(x / pl, z / pl, seed + 501, int(p["plat_oct"]), 0.5, 2.0, null, p)
	return ss((n - float(p["plat_thr"])) / float(p["plat_width"]))


static func erode_weight(temp: float, moist: float, land: float, p: Dictionary = P) -> float:
	var cold: float = ss((float(p["erode_hot"]) - temp) / float(p["erode_soft"]))
	var wet: float = ss((moist - float(p["erode_dry"])) / float(p["erode_soft"]))
	return cold * wet * land


static func plateau_weight(temp: float, moist: float, land: float, p: Dictionary = P) -> float:
	var hot: float = ss((temp - float(p["plat_cool"])) / float(p["plat_soft"]))
	var dry: float = ss((float(p["plat_wet"]) - moist) / float(p["plat_soft"]))
	return hot * dry * land


static func biome_weights(temp: float, moist: float,
		dTx: float, dTz: float, dMx: float, dMz: float,
		h: float, slope01: float, p: Dictionary = P) -> Dictionary:
	var grad: float = sqrt(dTx * dTx + dTz * dTz) + sqrt(dMx * dMx + dMz * dMz)
	var sharp: float = ss(grad / float(p["climate_grad_scale"]))
	var eps: float = float(p["biome_eps_calm"]) + \
			(float(p["biome_eps_sharp"]) - float(p["biome_eps_calm"])) * sharp
	var raw: Dictionary = {}
	var total: float = 0.0
	for entry in p["biome_anchors"]:
		var name: String = entry[0]
		var at: float = float(entry[1])
		var am: float = float(entry[2])
		var prior: float = float(entry[4])
		var d: float = sqrt((temp - at) * (temp - at) + (moist - am) * (moist - am))
		var w: float = prior / (eps + d)
		if name == "snow":
			w *= ss((h - float(p["biome_snow_h"])) / float(p["biome_snow_soft"]))
		raw[name] = w
		total += w
	if total > 0.0:
		for k in raw.keys():
			raw[k] = float(raw[k]) / total
	# 高度硬门控：超过雪线后积雪比例直接压制其它群系，
	# 否则先验权重会把雪山稀释成绿丘（实测 4633m 峰顶仍 60% 绿）。
	var snow_gate: float = ss((h - float(p["snow_gate_h"])) / \
			float(p["snow_gate_soft"]))
	if snow_gate > 0.0:
		for k in raw.keys():
			raw[k] = float(raw[k]) * (1.0 - snow_gate)
		raw["snow"] = float(raw.get("snow", 0.0)) + snow_gate
	var rock: float = ss((slope01 - float(p["rock_slope_start"])) / \
			(float(p["rock_slope_full"]) - float(p["rock_slope_start"])))
	if rock > 0.0:
		for k in raw.keys():
			raw[k] = float(raw[k]) * (1.0 - rock)
		raw["rock"] = rock
	return raw


static func river_band(seed: int, qx: float, qz: float, p: Dictionary = P) -> float:
	var l: float = float(p["river_warp_l"])
	var wa: float = float(p["river_warp_amp"])
	var wx: float = qx + wa * 2.0 * (fbm(qx / l, qz / l, seed + 811, 3, 0.5, 2.0, 0.75, p) - 0.5)
	var wz: float = qz + wa * 2.0 * (fbm(qx / l + 31.0, qz / l - 17.0, seed + 812, 3, 0.5, 2.0, 0.75, p) - 0.5)
	var l2: float = l * 0.35
	wx += wa * 0.6 * 2.0 * (fbm(qx / l2, qz / l2, seed + 813, 3, 0.5, 2.0, 0.75, p) - 0.5)
	wz += wa * 0.6 * 2.0 * (fbm(qx / l2 + 7.0, qz / l2 + 11.0, seed + 814, 3, 0.5, 2.0, 0.75, p) - 0.5)
	var n: float = fbm(wx / float(p["river_l"]), wz / float(p["river_l"]),
			seed + 701, int(p["river_oct"]), 0.5, 2.0, 0.75, p)
	return 1.0 - ss((n - float(p["river_lo"])) / float(p["river_w"]))


static func river_carve(seed: int, qx: float, qz: float, h: float,
		ocean: bool, temp: float, moist: float, land: float,
		p: Dictionary = P) -> Array:
	if not bool(p["river_on"]) or ocean or h < float(p["river_floor"]) or land < 0.02:
		return [h, false]
	var band: float = river_band(seed, qx, qz, p)
	if band < 0.02:
		return [h, false]
	var wet: float = ss((moist - float(p["river_dry"])) / float(p["river_soft"]))
	var low: float = ss((float(p["river_ceil"]) - h) / float(p["river_soft_h"]))
	var sel: float = wet * low * land
	if sel < 0.01:
		return [h, false]
	return [h - float(p["river_amp"]) * band * sel, true]


static func evaluate(seed: int, x: float, z: float, p: Dictionary = P) -> Array:
	var q: Vector2 = warp(seed, x, z, p)
	var qx: float = q.x
	var qz: float = q.y
	# 极低频骨架先定大格局：mega>0 的隆起带连成大陆与绵延山脉，
	# mega<0 的沉降带连成巨大深海盆地。meso 只在海岸带附近调制出群岛。
	var mg: float = mega(seed, qx, qz, p)
	var ms: float = meso(seed, qx, qz, p)
	var c_raw: float = continent(seed, qx, qz, p)
	var coast: float = 1.0 - minf(1.0, absf(c_raw) / 0.45)
	var c: float = c_raw + mg * float(p["mega_cont"]) + \
			ms * float(p["meso_cont"]) * coast
	var ocean: bool = c < 0.0
	var cl: Array = climate(seed, qx, qz, p)
	var temp: float = float(cl[0])
	var moist: float = float(cl[1])
	var land: float = ss(c / float(p["land_edge"]))
	var sea_w: float = 1.0 - land
	# 高度 = 海陆基准 + 骨架起伏 + 中频群岛起伏（海岸带最强，内陆/深海最弱）
	var h: float = c * float(p["cont_amp"]) + mg * float(p["mega_amp"]) + \
			ms * float(p["meso_amp"]) * (0.3 + 0.7 * coast)

	var hill: float = (fbm(qx / float(p["hill_l"]), qz / float(p["hill_l"]),
			seed + 403, int(p["hill_oct"]), 0.5, 2.0, null, p) - 0.5) * 2.0
	h += hill * float(p["hill_amp"]) * land

	var ridge: float = incremental_fbm(qx / float(p["mtn_l"]), qz / float(p["mtn_l"]),
			seed + 401, p["mtn_bands"], float(p["mtn_comp"]), p)
	# 山脉沿 mega 隆升带增强：骨架高的地方即使局地 mask 低也会起山，
	# 于是山脉能跨越多个 24km 的 cont 周期连成一条绵延带。
	var mask: float = clampf(fbm(qx / float(p["mtn_mask_l"]), qz / float(p["mtn_mask_l"]),
			seed + 402, int(p["mtn_mask_oct"]), 0.5, 2.0, null, p) + \
			maxf(0.0, mg) * float(p["mega_ridge"]), 0.0, 1.0)
	var cold: float = ss((float(p["mtn_hot"]) - temp) / float(p["mtn_soft"]))
	var wet: float = ss((moist - float(p["mtn_dry"])) / float(p["mtn_soft"]))
	h += ridge * mask * cold * wet * land * float(p["mtn_amp"])

	# 造山带：mega 隆升强度直接决定山脉主体高度，ridge 只在上面刻脊线纹理。
	# 这样山脉能跨越多个 cont 周期连成几百公里的山脉，而不是零散鼓包。
	var orogeny: float = maxf(0.0, mg)
	h += orogeny * land * float(p["orogeny_amp"]) + \
			ridge * orogeny * land * float(p["orogeny_ridge"])

	var trench: float = incremental_fbm(qx / float(p["trench_l"]), qz / float(p["trench_l"]),
			seed + 404, p["trench_bands"], float(p["trench_comp"]), p)
	# 海沟在 mega 沉降带加深，让深海盆地有真正的深度层次而不是零散洼地。
	h -= trench * sea_w * float(p["trench_amp"]) * \
			(1.0 + maxf(0.0, -mg) * float(p["mega_trench"]))

	var ew: float = erode_weight(temp, moist, land, p)
	var pw: float = plateau_weight(temp, moist, land, p)
	var sw: float = ew + pw
	if sw > 0.02:
		var we: float = ew / sw
		var shape: float = we * erosion_shape(seed, qx, qz, p)
		if we < 1.0:
			shape += (1.0 - we) * plateau(seed, qx, qz, p)
		h += max(float(p["erode_amp"]), float(p["plat_amp"])) * shape * sw

	var detail: float = (fbm(qx / float(p["detail_l"]), qz / float(p["detail_l"]),
			seed + 601, int(p["detail_oct"]), 0.5, 2.0, null, p) - 0.5) * 2.0
	h += detail * float(p["detail_amp"]) * land

	var carve: Array = river_carve(seed, qx, qz, h, ocean, temp, moist, land, p)
	h = float(carve[0])
	return [h, ocean, temp, moist, cl[2], cl[3], cl[4], cl[5], bool(carve[1])]


static func height(seed: int, x: float, z: float, p: Dictionary = P) -> float:
	return float(evaluate(seed, x, z, p)[0])


static func normal_world(seed: int, x: float, z: float, eps: float = 1.0,
		p: Dictionary = P) -> Vector3:
	var hl: float = height(seed, x - eps, z, p)
	var hr: float = height(seed, x + eps, z, p)
	var hd: float = height(seed, x, z - eps, p)
	var hu: float = height(seed, x, z + eps, p)
	var gx: float = (hr - hl) / (2.0 * eps * CELL_M)
	var gz: float = (hu - hd) / (2.0 * eps * CELL_M)
	var inv: float = 1.0 / sqrt(1.0 + gx * gx + gz * gz)
	return Vector3(-gx * inv, inv, -gz * inv)


## 等价于 Python 的 H()：返回渲染所需的完整 Sample 字段。
static func sample(seed: int, x: float, z: float, p: Dictionary = P) -> Dictionary:
	var e: Array = evaluate(seed, x, z, p)
	var h: float = float(e[0])
	var ocean: bool = bool(e[1])
	var temp: float = float(e[2])
	var moist: float = float(e[3])
	var n: Vector3 = normal_world(seed, x, z, 1.0, p)
	var slope01: float = 1.0 - n.y
	var weights: Dictionary = {}
	if ocean:
		weights["ocean"] = 1.0
	else:
		weights = biome_weights(temp, moist, float(e[4]), float(e[5]),
				float(e[6]), float(e[7]), h, slope01, p)
	var mat: int = 0
	var best: float = -1.0
	for k in weights.keys():
		if float(weights[k]) > best:
			best = float(weights[k])
			mat = int(TerrainParams.mat_id(k))
	return {
		"h": h, "ocean": ocean, "temp": temp, "moist": moist,
		"mat": mat, "normal": n, "slope01": slope01,
		"weights": weights, "carved": bool(e[8]),
	}


static func blend_biome(weights: Dictionary) -> Color:
	var r: float = 0.0
	var g: float = 0.0
	var b: float = 0.0
	for k in weights.keys():
		var c: Array = BIOME_RGB.get(k, [128, 128, 128])
		var w: float = float(weights[k])
		r += float(c[0]) * w
		g += float(c[1]) * w
		b += float(c[2]) * w
	return Color(r / 255.0, g / 255.0, b / 255.0)
