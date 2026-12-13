class_name TerrainLOD
extends RefCounted
## terrain_lod.py 的端口：按相机距离连续退化的环形 LOD。
## 只删高频、不换骨架：低 LOD 与 LOD0 共用同一 warp / 大陆 / 气候 / 山系掩码。
## 被截断的层使用「完整层数的归一化常数」，避免 octave 变化抬升整体高度。

const TIERS: Array = [
	{"name": "L0 全量", "mtn": 3, "trench": 3, "erode": 12, "plateau": true, "detail": 2, "river": true, "cont": 5, "hill": 4, "climate": true},
	{"name": "L1 免河网", "mtn": 3, "trench": 3, "erode": 6, "plateau": true, "detail": 0, "river": false, "cont": 5, "hill": 4, "climate": true},
	{"name": "L2 中山系", "mtn": 2, "trench": 2, "erode": 3, "plateau": false, "detail": 0, "river": false, "cont": 5, "hill": 4, "climate": true},
	{"name": "L3 远山系", "mtn": 1, "trench": 1, "erode": 0, "plateau": false, "detail": 0, "river": false, "cont": 5, "hill": 4, "climate": true},
	{"name": "L4 大陆骨架", "mtn": 0, "trench": 0, "erode": 0, "plateau": false, "detail": 0, "river": false, "cont": 3, "hill": 2, "climate": false},
]

## 世界单位：米（Python 里是格 × CELL_M）。
const RINGS: Array = [7200.0, 21600.0, 72000.0, 216000.0]
const BLEND: float = 0.10
const HYDRO_FADE: Array = [0.85, 1.15]


static func fbm_fixed(x: float, z: float, seed: int, keep: int,
		full: int, p: Dictionary, gain: float = 0.5,
		lac: float = 2.0, rot: Variant = null) -> float:
	var r: float = float(p["fbm_rot"]) if rot == null else float(rot)
	var norm_full: float = 0.0
	var g: float = 1.0
	for i in range(full):
		norm_full += g
		g *= gain
	var amp: float = 1.0
	var total: float = 0.0
	var qx: float = x
	var qz: float = z
	var ca: float = cos(r)
	var sa: float = sin(r)
	var s: int = seed
	for i in range(keep):
		total += TerrainKernel.value_noise(qx, qz, s) * amp
		amp *= gain
		var nx: float = (ca * qx - sa * qz) * lac
		var nz: float = (sa * qx + ca * qz) * lac
		qx = nx
		qz = nz
		s += 1013
	return total / norm_full


static func incremental_fixed(x: float, z: float, seed: int,
		bands: Array, keep: int, comp: float, p: Dictionary) -> float:
	var wsum: float = 0.0
	for band in bands:
		wsum += float(band[1])
	if keep <= 0 or wsum <= 0.0:
		return 0.0
	var total: float = 0.0
	for j in range(mini(keep, bands.size())):
		var band: Array = bands[j]
		total += float(band[1]) * TerrainKernel.fbm(
				x * float(band[0]), z * float(band[0]), seed + j * 17,
				int(band[2]), 0.5, 2.0, null, p)
	return (total / wsum) * comp


static func erosion_fixed(seed: int, x: float, z: float,
		keep: int, p: Dictionary) -> float:
	var full: int = int(p["erode_oct"])
	if keep <= 0:
		return 0.0
	var norm_full: float = 0.0
	var g: float = 1.0
	for i in range(full):
		norm_full += g
		g *= float(p["erode_gain"])
	var inv_l: float = 1.0 / float(p["erode_l"])
	var qx: float = x * inv_l
	var qz: float = z * inv_l
	var ca: float = cos(float(p["erode_rot"]))
	var sa: float = sin(float(p["erode_rot"]))
	var lac: float = float(p["erode_lac"])
	var a: float = 0.0
	var b: float = 1.0
	var gx: float = 0.0
	var gz: float = 0.0
	var s: int = seed
	for i in range(keep):
		var r: Array = TerrainKernel.noised(qx, qz, s)
		var dx: float = float(r[1])
		var dz: float = float(r[2])
		gx += dx
		gz += dz
		a += b * (2.0 * float(r[0]) - 1.0) / \
				(1.0 + float(p["erode_damp"]) * (gx * gx + gz * gz))
		b *= float(p["erode_gain"])
		var nx: float = (ca * qx - sa * qz) * lac
		var nz: float = (sa * qx + ca * qz) * lac
		qx = nx
		qz = nz
		s += 1301
	return a / norm_full


## 返回 [h, ocean, temp, moist, land]；tier=0 与内核全量一致。
static func eval_tier(seed: int, x: float, z: float, tier: int,
		p: Dictionary) -> Array:
	var idx: int = clampi(tier, 0, TIERS.size() - 1)
	var t: Dictionary = TIERS[idx]
	var q: Vector2 = TerrainKernel.warp(seed, x, z, p)
	var qx: float = q.x
	var qz: float = q.y
	var c: float
	if int(t["cont"]) >= int(p["cont_oct"]):
		c = TerrainKernel.continent(seed, qx, qz, p)
	else:
		c = fbm_fixed(qx / float(p["cont_l"]), qz / float(p["cont_l"]),
				seed + 201, int(t["cont"]), int(p["cont_oct"]), p) * 2.0 - 1.0
	var ocean: bool = c < 0.0
	var temp: float = 0.5
	var moist: float = 0.5
	var dTx: float = 0.0
	var dTz: float = 0.0
	var dMx: float = 0.0
	var dMz: float = 0.0
	if bool(t["climate"]):
		var cl: Array = TerrainKernel.climate(seed, qx, qz, p)
		temp = float(cl[0]); moist = float(cl[1])
		dTx = float(cl[2]); dTz = float(cl[3])
		dMx = float(cl[4]); dMz = float(cl[5])
	var land: float = TerrainKernel.ss(c / float(p["land_edge"]))
	var sea_w: float = 1.0 - land
	var h: float = c * float(p["cont_amp"])

	var hill: float = (fbm_fixed(qx / float(p["hill_l"]), qz / float(p["hill_l"]),
			seed + 403, int(t["hill"]), int(p["hill_oct"]), p) - 0.5) * 2.0
	h += hill * float(p["hill_amp"]) * land

	if int(t["mtn"]) > 0:
		var ridge: float = incremental_fixed(qx / float(p["mtn_l"]),
				qz / float(p["mtn_l"]), seed + 401, p["mtn_bands"],
				int(t["mtn"]), float(p["mtn_comp"]), p)
		var mask: float = TerrainKernel.fbm(qx / float(p["mtn_mask_l"]),
				qz / float(p["mtn_mask_l"]), seed + 402,
				int(p["mtn_mask_oct"]), 0.5, 2.0, null, p)
		var cold: float = TerrainKernel.ss((float(p["mtn_hot"]) - temp) / float(p["mtn_soft"]))
		var wet: float = TerrainKernel.ss((moist - float(p["mtn_dry"])) / float(p["mtn_soft"]))
		h += ridge * mask * cold * wet * land * float(p["mtn_amp"])

	if int(t["trench"]) > 0:
		var trench: float = incremental_fixed(qx / float(p["trench_l"]),
				qz / float(p["trench_l"]), seed + 404, p["trench_bands"],
				int(t["trench"]), float(p["trench_comp"]), p)
		h -= trench * sea_w * float(p["trench_amp"])

	if int(t["erode"]) > 0 or bool(t["plateau"]):
		var ew: float = TerrainKernel.erode_weight(temp, moist, land, p)
		var pw: float = TerrainKernel.plateau_weight(temp, moist, land, p)
		var sw: float = ew + pw
		if sw > 0.02:
			var we: float = ew / sw
			var shape: float = 0.0
			if int(t["erode"]) > 0:
				shape += we * erosion_fixed(seed, qx, qz, int(t["erode"]), p)
			if bool(t["plateau"]) and we < 1.0:
				shape += (1.0 - we) * TerrainKernel.plateau(seed, qx, qz, p)
			h += max(float(p["erode_amp"]), float(p["plat_amp"])) * shape * sw

	if int(t["detail"]) > 0:
		var detail: float = (fbm_fixed(qx / float(p["detail_l"]),
				qz / float(p["detail_l"]), seed + 601, int(t["detail"]),
				int(p["detail_oct"]), p) - 0.5) * 2.0
		h += detail * float(p["detail_amp"]) * land

	if bool(t["river"]):
		var carve: Array = TerrainKernel.river_carve(
				seed, qx, qz, h, ocean, temp, moist, land, p)
		h = float(carve[0])

	return [h, ocean, temp, moist, land]


## 返回 [tier_lo, tier_hi, w]，w=0 表示不在过渡带。
static func ring_state(r: float) -> Array:
	var tier: int = 0
	for b in RINGS:
		if r < float(b):
			break
		tier += 1
	tier = mini(tier, TIERS.size() - 1)
	for i in range(RINGS.size()):
		var b: float = float(RINGS[i])
		var w: float = BLEND * b
		if absf(r - b) <= w:
			var u: float = TerrainKernel.ss((r - (b - w)) / (2.0 * w))
			return [i, i + 1, u]
	return [tier, tier, 0.0]


static func height_lod(seed: int, x: float, z: float,
		cx: float, cz: float, p: Dictionary) -> float:
	var r: float = sqrt((x - cx) * (x - cx) + (z - cz) * (z - cz))
	var st: Array = ring_state(r)
	var ha: float = float(eval_tier(seed, x, z, int(st[0]), p)[0])
	if int(st[1]) == int(st[0]) or float(st[2]) <= 0.0:
		return ha
	var hb: float = float(eval_tier(seed, x, z, int(st[1]), p)[0])
	return ha * (1.0 - float(st[2])) + hb * float(st[2])
