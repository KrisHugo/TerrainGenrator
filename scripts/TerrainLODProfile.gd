class_name TerrainLODProfile
extends RefCounted
## 玩家中心环形 LOD 的「挡位配置」。
##
## 一个挡位用极少参数描述整套环几何，再由 build() 派生：
##   - NEAR / MID / HIGH 三套环表（含每环 half_span / n / tier / r0 / r1 / hydro / shift）
##   - 所有依赖环几何的常量：中心吸附格、法线梯度步长、水系淡出边界、
##     海面间隙过渡半径、相机离地换档阈值
##
## 拓扑基准（growth=4、标准比例）下每环顶点数：
##   P0=33, L0=17, L1=17, L2..=9
## 相邻 step 比为 8/4/8/4/4/4，且 (n-1) 总被该比值整除 —— 这是 T-junction
## 边界吸附成立的前提。挡位缩放必须保持这条约束，build() 会逐环校验。
##
## 三种常用缩放：
##   detail：放大近景跨度但保持最内环 step（保精度，顶点数同比增加）
##   fast  ：放大跨度但保持每环顶点数（step 同比变粗，生成最省）
##   custom：直接给出每环顶点数 ns（高级用法）

const TOPO_NS: Array = [33, 17, 17, 9, 9, 9, 9]
const DEFAULT_GROWTH: float = 4.0
const DEFAULT_RINGS: int = 7
const DEFAULT_HYDRO_RINGS: int = 2
const BASE_HALF: float = 360.0

## 派生常量的比例基准（标准挡位实测值）。
const REF_HYDRO_EDGE: float = 1440.0
const REF_SEA_GAP_R1: float = 5760.0
const REF_ALT_ENTER_MID: float = 1200.0
const REF_ALT_EXIT_MID: float = 700.0
const REF_ALT_ENTER_HIGH: float = 4000.0
const REF_ALT_EXIT_HIGH: float = 2800.0

## 内置挡位。scale = 近景跨度相对 360m 的倍数；mode = detail / fast / custom。
const BUILTIN: Array = [
	{
		"id": "standard", "name": "标准 1×",
		"scale": 1.0, "mode": "detail",
		"desc": "P0 360m / step 22.5m，默认近景精度",
	},
	{
		"id": "detail_1_5x", "name": "精细 1.5×",
		"scale": 1.5, "mode": "detail",
		"desc": "近景跨度 540m，step 仍 22.5m，看得更远更细",
	},
	{
		"id": "detail_2x", "name": "精细 2×",
		"scale": 2.0, "mode": "detail",
		"desc": "近景跨度 720m，step 仍 22.5m，冷启动更久",
	},
	{
		"id": "detail_3x", "name": "精细 3×",
		"scale": 3.0, "mode": "detail",
		"desc": "近景跨度 1080m，step 仍 22.5m，顶点最多",
	},
	{
		"id": "fast_2x", "name": "省算 2×",
		"scale": 2.0, "mode": "fast",
		"desc": "近景跨度 720m，顶点数不变，step 45m，生成最快",
	},
	{
		"id": "fast_3x", "name": "省算 3×",
		"scale": 3.0, "mode": "fast",
		"desc": "近景跨度 1080m，顶点数不变，step 67.5m",
	},
]

static var _custom: Dictionary = {}  # id -> 原始配置字典


## 注册一个自定义挡位。返回校验错误文本，空串表示成功。
## 配置字段：
##   id(必填), name, scale, mode(detail/fast/custom), ns(仅 custom),
##   growth, rings, hydro_rings, desc
static func register(config: Dictionary) -> String:
	var id: String = str(config.get("id", "")).strip_edges()
	if id.is_empty():
		return "挡位 id 不能为空"
	if _has_builtin(id):
		return "id 与内置挡位冲突: " + id
	var b: Dictionary = build(config)
	var err: String = str(b.get("error", ""))
	if not err.is_empty():
		return err
	_custom[id] = config.duplicate(true)
	return ""


static func unregister(id: String) -> void:
	_custom.erase(id)


static func ids() -> Array:
	var out: Array = []
	for c in BUILTIN:
		out.append(str(c["id"]))
	for k in _custom.keys():
		out.append(str(k))
	return out


static func config_for(id: String) -> Dictionary:
	for c in BUILTIN:
		if str(c["id"]) == id:
			return c
	if _custom.has(id):
		return _custom[id] as Dictionary
	return {}


static func _has_builtin(id: String) -> bool:
	for c in BUILTIN:
		if str(c["id"]) == id:
			return true
	return false


## 从 ConfigFile 加载自定义挡位。每个 section 名即 id，section 内的键值对即配置。
## 例：
##   [my_profile]
##   name = "我的挡位"
##   scale = 2.5
##   mode = "detail"
static func load_file(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var cfg: ConfigFile = ConfigFile.new()
	var e: int = cfg.load(path)
	if e != OK:
		return "读取挡位配置失败: %s (错误 %d)" % [path, e]
	var first_err: String = ""
	for section in cfg.get_sections():
		var d: Dictionary = {"id": str(section)}
		for key in cfg.get_section_keys(section):
			d[str(key)] = cfg.get_value(section, key)
		var err: String = register(d)
		if not err.is_empty() and first_err.is_empty():
			first_err = "挡位 [%s]: %s" % [str(section), err]
	return first_err


## 构建完整挡位。返回字典，出错时含 "error" 字段。
static func build(config: Dictionary) -> Dictionary:
	var id: String = str(config.get("id", "custom"))
	var name: String = str(config.get("name", id))
	var scale: float = float(config.get("scale", 1.0))
	var mode: String = str(config.get("mode", "detail"))
	var growth: float = float(config.get("growth", DEFAULT_GROWTH))
	var rings: int = int(config.get("rings", DEFAULT_RINGS))
	var hydro_rings: int = int(config.get("hydro_rings", DEFAULT_HYDRO_RINGS))
	if scale <= 0.0 or growth <= 1.0:
		return {"error": "scale 必须 >0 且 growth >1"}
	if rings < 3 or rings > TOPO_NS.size():
		return {"error": "rings 必须在 3..%d" % TOPO_NS.size()}
	if hydro_rings < 1 or hydro_rings >= rings - 1:
		return {"error": "hydro_rings 必须 >=1 且 < rings-1"}

	# 每环顶点数：custom 直接给；detail 保 step（顶点数随跨度增）；fast 保顶点数。
	var ns: Array = []
	if mode == "custom":
		ns = (config.get("ns", []) as Array).duplicate()
		if ns.size() != rings:
			return {"error": "custom 模式的 ns 长度必须等于 rings"}
		for v in ns:
			if int(v) < 5 or int(v) % 2 == 0:
				return {"error": "ns 每项必须是 >=5 的奇数"}
	else:
		var step_scale: float = scale if mode == "detail" else 1.0
		for i in range(rings):
			ns.append(int(roundf((float(TOPO_NS[i]) - 1.0) * step_scale)) + 1)

	# 环几何：half = base_half * growth^i, step = 2*half/(n-1)
	var halves: Array = []
	var steps: Array = []
	var base_half: float = BASE_HALF * scale
	for i in range(rings):
		var half: float = base_half * pow(growth, float(i))
		var step: float = 2.0 * half / float(int(ns[i]) - 1)
		halves.append(half)
		steps.append(step)

	# 校验 T-junction：相邻 step 必须整数比，且细环 (n-1) 被该比值整除。
	for i in range(rings - 1):
		var ratio_f: float = float(steps[i + 1]) / float(steps[i])
		var ratio: int = roundi(ratio_f)
		if ratio <= 1 or absf(ratio_f - float(ratio)) > 0.01:
			return {"error": "环 %d→%d step 比非整数 (%.4f)，无法做 T-junction 吸附" % [i, i + 1, ratio_f]}
		if (int(ns[i]) - 1) % ratio != 0:
			return {"error": "环 %d 的 (n-1)=%d 不能被 step 比 %d 整除" % [i, int(ns[i]) - 1, ratio]}

	# 生成三套环表。列：key, half, n, tier, r0, r1, hydro, shift
	var near: Array = []
	var tier_of: Array = [0, 0, 1, 2, 3, 4, 4]
	for i in range(rings):
		var r0: float = 0.0 if i == 0 else float(halves[i - 1])
		near.append([
			"P0" if i == 0 else "L%d" % (i - 1),
			float(halves[i]), int(ns[i]),
			int(tier_of[mini(i, tier_of.size() - 1)]),
			r0, float(halves[i]), i < hydro_rings, float(steps[i]),
		])

	# MID：合并 P0+L0 为 0..halves[1]，沿用 L0 的 n；HIGH：再合并 L1。
	var mid: Array = []
	mid.append(["P0M", float(halves[1]), int(ns[1]), 0, 0.0,
			float(halves[1]), true, float(steps[1])])
	for i in range(2, rings):
		mid.append((near[i] as Array).duplicate())
	var high: Array = []
	high.append(["P0H", float(halves[2]), int(ns[2]), 0, 0.0,
			float(halves[2]), true, float(steps[2])])
	for i in range(3, rings):
		high.append((near[i] as Array).duplicate())

	# 派生常量：全部随挡位几何缩放，保证放大跨度后浅滩/换档/法线仍然对齐。
	var hydro_edge: float = float(halves[hydro_rings - 1])
	var sea_gap_r1: float = float(halves[hydro_rings])
	var edge_k: float = hydro_edge / REF_HYDRO_EDGE
	var gap1_k: float = sea_gap_r1 / REF_SEA_GAP_R1
	var center_snap: float = float(steps[0])
	var tris: int = 0
	for d in near:
		tris += 2 * (int(d[2]) - 1) * (int(d[2]) - 1)

	return {
		"id": id, "name": name, "desc": str(config.get("desc", "")),
		"scale": scale, "mode": mode,
		"near": near, "mid": mid, "high": high,
		"rings": rings, "vertices": _sum_vertices(near), "triangles": tris,
		"p0_step": center_snap, "p0_half": float(halves[0]),
		"center_snap": center_snap,
		"grad_step": center_snap,
		"hydro_edge": hydro_edge,
		"hydro_fade": hydro_edge * 0.25,
		"sea_gap_r0": hydro_edge,
		"sea_gap_r1": sea_gap_r1,
		"alt_enter_mid": REF_ALT_ENTER_MID * edge_k,
		"alt_exit_mid": REF_ALT_EXIT_MID * edge_k,
		"alt_enter_high": REF_ALT_ENTER_HIGH * gap1_k,
		"alt_exit_high": REF_ALT_EXIT_HIGH * gap1_k,
	}


static func _sum_vertices(defs: Array) -> int:
	var v: int = 0
	for d in defs:
		var n: int = int(d[2])
		v += n * n
	return v


## 供 HUD/测试用的单行摘要。
static func summary(b: Dictionary) -> String:
	if b.is_empty() or b.has("error"):
		return "无效挡位"
	return "%s | P0 ±%.0fm step %.1fm | %d环 %d顶点 %d三角" % [
		str(b["name"]), float(b["p0_half"]), float(b["p0_step"]),
		int(b["rings"]), int(b["vertices"]), int(b["triangles"]),
	]
