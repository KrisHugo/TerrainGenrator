class_name TerrainParams
extends RefCounted
## terrain_presets.py 的端口：命名预设 + 噪声标签化岛屿遮罩。

const PRESETS: Dictionary = {
	"default_v33": {
		"desc": "当前生产状态：35% 陆地、碎群岛",
		"kernel": {}, "sea": 0.0, "island": null,
	},
	"archipelago": {
		"desc": "强化群岛：默认大陆尺度 + 短 octave 小岛",
		"kernel": {"cont_l": 6000.0, "cont_oct": 5}, "sea": 0.0, "island": null,
	},
	"continental": {
		"desc": "大陆化：55% 陆地",
		"kernel": {"cont_l": 9000.0, "cont_oct": 4}, "sea": -200.0, "island": null,
	},
	"pangea": {
		"desc": "盘古大陆：连片大陆",
		"kernel": {"cont_l": 12000.0}, "sea": -250.0, "island": null,
	},
	"island_chain": {
		"desc": "标签化岛链",
		"kernel": {"cont_l": 9000.0, "cont_oct": 4}, "sea": 0.0,
		"island": {
			"tag_l": 16000.0, "tag_oct": 2, "tag_seed": 1701,
			"thr": 0.54, "soft": 0.10, "plateau": 0.80,
			"amp_l": 9000.0, "amp_oct": 2, "amp_seed": 2702,
			"amp_thr": 0.42, "amp_soft": 0.12, "sea_soft": 25.0,
		},
	},
	"island_scattered": {
		"desc": "标签化散岛",
		"kernel": {"cont_l": 6000.0, "cont_oct": 4}, "sea": 0.0,
		"island": {
			"tag_l": 10000.0, "tag_oct": 2, "tag_seed": 1701,
			"thr": 0.59, "soft": 0.09, "plateau": 0.72,
			"amp_l": 7000.0, "amp_oct": 2, "amp_seed": 2702,
			"amp_thr": 0.45, "amp_soft": 0.10, "sea_soft": 25.0,
		},
	},
}

const MAT_ID: Dictionary = {
	"ocean": 0, "grass": 1, "forest": 2, "desert": 3,
	"snow": 4, "rock": 5,
}


static func mat_id(name: String) -> int:
	return int(MAT_ID.get(name, 0))


static func preset_names() -> Array:
	return PRESETS.keys()


static func params_for(name: String) -> Dictionary:
	var cfg: Dictionary = PRESETS.get(name, PRESETS["default_v33"])
	return TerrainKernel.params_with(cfg["kernel"])


static func sea_for(name: String) -> float:
	var cfg: Dictionary = PRESETS.get(name, PRESETS["default_v33"])
	return float(cfg["sea"])


static func island_cfg(name: String) -> Variant:
	var cfg: Dictionary = PRESETS.get(name, PRESETS["default_v33"])
	return cfg["island"]


static func island_fields(seed: int, x: float, z: float,
		cfg: Dictionary, p: Dictionary) -> Array:
	var n: float = TerrainKernel.fbm(x / float(cfg["tag_l"]), z / float(cfg["tag_l"]),
			seed + int(cfg["tag_seed"]), int(cfg["tag_oct"]), 0.5, 2.0,
			float(p["fbm_rot"]), p)
	var a: float = TerrainKernel.fbm(x / float(cfg["amp_l"]), z / float(cfg["amp_l"]),
			seed + int(cfg["amp_seed"]), int(cfg["amp_oct"]), 0.5, 2.0,
			float(p["fbm_rot"]), p)
	var u: float = TerrainKernel.ss((n - float(cfg["thr"])) / float(cfg["soft"]))
	var amp: float = 0.55 + 0.45 * TerrainKernel.ss(
			(a - float(cfg["amp_thr"])) / float(cfg["amp_soft"]))
	var fall: float = maxf(1e-6, 1.0 - float(cfg["plateau"]))
	var m: float = TerrainKernel.ss((u - fall) / fall) * amp
	return [u, amp, m]


static func mask_at(seed: int, x: float, z: float,
		preset: String, p: Dictionary) -> float:
	var cfg: Variant = island_cfg(preset)
	if cfg == null:
		return 1.0
	return float(island_fields(seed, x, z, cfg, p)[2])


static func shape_base(h: float, mask: float, sea: float) -> float:
	if mask >= 1.0:
		return h
	var pos: float = h - sea
	if pos <= 0.0:
		return h
	return h - (1.0 - mask) * pos
