class_name TerrainFluvial
extends RefCounted
## terrain_v32_fluvial.py 的端口：局部水系润色层（v33）。
## 折扣 D8 + 找圈水位 + 跨块 halo + 粗选调度 + 河网下切。
## 关键纪律：内核 kernel.height() 绝不回调本模块，避免递归；
## 河网下切是独立叠加层 carved_height()，由调用方显式使用。

const FP: Dictionary = {
	"chunk": 2000,          # 块边长（格）
	"step": 20.0,           # 块内采样步长（格）
	"halo": 24,             # 跨块光环（采样格数）
	"flow_decay_base": 0.55,
	"flow_decay_wet": 0.40,
	"flow_eps": 0.03,
	"flow_q0_exp": 2.0,
	"flow_max_steps": 256,
	"flow_thr_q": 0.84,
	"smooth_on": true,
	"smooth_reach": 1.0,
	"smooth_w_center": 0.5,
	"smooth_grad_d": 1.0,
	"basin_min": 6,
	"water_l": 2400.0,
	"water_amp": 55.0,
	"water_wet_boost": 0.35,
	"water_dry_temp": 0.70,
	"water_dry_moist": 0.33,
	"lake_ceil": 340.0,
	"lake_soft": 160.0,
	"sea": 0.0,
	"zone_on": true,
	"zone_l": 9000.0,
	"zone_thr": 0.30,
	"zone_moist_lo": 0.34,
	"zone_moist_w": 0.12,
	"carve_on": true,
	"carve_amp": 16.0,
	"carve_ceil": 340.0,
	"carve_soft_h": 140.0,
	"carve_dry": 0.42,
	"carve_soft_m": 0.22,
}

## 在线交互用的快速 D8 尺度（对应 sim_server.FAST_D8 / FAST_FLUVIAL）。
const FAST: Dictionary = {
	"chunk": 8000.0, "step": 80.0, "halo": 6.0,
	"flow_max_steps": 64.0, "flow_thr_q": 0.84,
}

const D8: Array = [
	Vector2i(-1, -1), Vector2i(0, -1), Vector2i(1, -1), Vector2i(-1, 0),
	Vector2i(1, 0), Vector2i(-1, 1), Vector2i(0, 1), Vector2i(1, 1),
]

const KIND_NONE: int = 0
const KIND_SEA: int = 1
const KIND_LAKE: int = 2
const KIND_DRY: int = 3

static var _blocks: Dictionary = {}
static var _thresholds: Dictionary = {}
static var _zones: Dictionary = {}
static var _cfg: Dictionary = FP.duplicate()
static var _lock: Mutex = Mutex.new()


static func configure(overrides: Dictionary) -> void:
	_lock.lock()
	_cfg = FP.duplicate()
	for k in overrides.keys():
		_cfg[k] = overrides[k]
	_blocks.clear()
	_thresholds.clear()
	_zones.clear()
	_lock.unlock()


static func cfg() -> Dictionary:
	return _cfg


static func fp(key: String) -> float:
	return float(_cfg[key])


static func chunk_size() -> int:
	return int(_cfg["chunk"])


static func clear_cache() -> void:
	_lock.lock()
	_blocks.clear()
	_thresholds.clear()
	_zones.clear()
	_lock.unlock()


static func zone_select(seed: int, bx: int, bz: int, p: Dictionary) -> Array:
	var chunk: int = chunk_size()
	var cx: float = float(bx + 0.5) * float(chunk)
	var cz: float = float(bz + 0.5) * float(chunk)
	var q: Vector2 = TerrainKernel.warp(seed, cx, cz, p)
	var c: float = TerrainKernel.continent(seed, q.x, q.y, p)
	if c <= 0.0:
		return [false, 0.0]
	var cl: Array = TerrainKernel.climate(seed, q.x, q.y, p)
	var zfield: float = TerrainKernel.fbm(cx / fp("zone_l"), cz / fp("zone_l"),
			seed + 1331, 2, 0.5, 2.0, 0.75, p)
	var wet: float = TerrainKernel.ss((float(cl[1]) - fp("zone_moist_lo")) / fp("zone_moist_w"))
	var w: float = zfield * wet
	return [w >= fp("zone_thr"), w]


static func analyze_block(seed: int, bx: int, bz: int,
		p: Dictionary) -> Dictionary:
	var chunk: int = chunk_size()
	var step: float = fp("step")
	var n: int = int(round(float(chunk) / step))
	var halo: int = int(fp("halo"))
	var size: int = n + 2 * halo
	var total: int = size * size
	var x0: float = float(bx * chunk)
	var z0: float = float(bz * chunk)

	var h: Array = []
	var mol: Array = []
	var tmp: Array = []
	h.resize(total); mol.resize(total); tmp.resize(total)
	for jj in range(size):
		var z: float = z0 + float(jj - halo) * step
		for ii in range(size):
			var x: float = x0 + float(ii - halo) * step
			var k: int = jj * size + ii
			h[k] = TerrainKernel.height(seed, x, z, p)
			var q: Vector2 = TerrainKernel.warp(seed, x, z, p)
			var cl: Array = TerrainKernel.climate(seed, q.x, q.y, p)
			mol[k] = float(cl[1])
			tmp[k] = float(cl[0])

	# D8 下游（扩展网格内最低邻居）
	var dn: Array = []
	dn.resize(total)
	for k in range(total):
		dn[k] = -1
	for jj in range(size):
		for ii in range(size):
			var k: int = jj * size + ii
			var best: float = float(h[k])
			var bk: int = -1
			for d in D8:
				var nj: int = jj + d.y
				var ni: int = ii + d.x
				if nj < 0 or nj >= size or ni < 0 or ni >= size:
					continue
				var nk: int = nj * size + ni
				if float(h[nk]) < best:
					best = float(h[nk])
					bk = nk
			dn[k] = bk

	# 折扣 D8 汇流量
	var A: Array = []
	A.resize(total)
	for k in range(total):
		A[k] = 0.0
	var dec_base: float = fp("flow_decay_base")
	var dec_wet: float = fp("flow_decay_wet")
	var eps: float = fp("flow_eps")
	var expo: float = fp("flow_q0_exp")
	var cap: int = int(fp("flow_max_steps"))
	for k in range(total):
		var q0: float = pow(float(mol[k]), expo) * maxf(0.2, float(tmp[k]))
		if q0 < eps:
			continue
		var q: float = q0
		var cur: int = k
		for s in range(cap):
			A[cur] = float(A[cur]) + q
			var nd: int = int(dn[cur])
			if nd < 0:
				break
			cur = nd
			q *= dec_base + dec_wet * float(mol[cur])
			if q < eps:
				break

	# 找圈：每格沿 D8 走到 sink；路径压缩加速
	var sink_of: Array = []
	sink_of.resize(total)
	for k in range(total):
		sink_of[k] = -1
	for start in range(total):
		var path: Array = []
		var cur: int = start
		var guard: int = 0
		while int(sink_of[cur]) < 0 and int(dn[cur]) >= 0 and guard < total:
			path.append(cur)
			cur = int(dn[cur])
			guard += 1
		var root: int = int(sink_of[cur]) if int(sink_of[cur]) >= 0 else cur
		for pth in path:
			sink_of[pth] = root

	# 按 sink 分组（只关心正式辖区附近，光环用于闭合）
	var members: Dictionary = {}
	for k in range(total):
		var root: int = int(sink_of[k])
		if not members.has(root):
			members[root] = []
		members[root].append(k)

	var circles: Array = []
	var lvl_by_sink: Dictionary = {}
	for root in members.keys():
		var cells: Array = members[root]
		if cells.size() < int(fp("basin_min")):
			continue
		var touches: bool = false
		for k in cells:
			var jj: int = int(k) / size
			var ii: int = int(k) % size
			if jj == 0 or ii == 0 or jj == size - 1 or ii == size - 1:
				touches = true
				break
		if touches:
			continue
		var edge_hs: Array = []
		for k in cells:
			var jj: int = int(k) / size
			var ii: int = int(k) % size
			var is_edge: bool = false
			for d in D8:
				var nj: int = jj + d.y
				var ni: int = ii + d.x
				if nj < 0 or nj >= size or ni < 0 or ni >= size:
					continue
				var nk: int = nj * size + ni
				if int(sink_of[nk]) != int(root):
					is_edge = true
					break
			if is_edge:
				edge_hs.append(float(h[k]))
		if edge_hs.is_empty():
			continue
		edge_hs.sort()
		var sink_h: float = float(h[int(root)])
		var cell_hs: Array = []
		for k in cells:
			cell_hs.append(float(h[k]))
		cell_hs.sort()
		var q35: float = float(cell_hs[int(float(cell_hs.size()) * 0.35)])
		var top: float = maxf(sink_h + 2.0, q35)
		var spill: float = float(edge_hs[0])
		var sj: int = int(root) / size
		var si: int = int(root) % size
		var sx: float = x0 + float(si - halo) * step
		var sz: float = z0 + float(sj - halo) * step
		var wfield: float = TerrainKernel.fbm(sx / fp("water_l"), sz / fp("water_l"),
				seed + 911, 2, 0.5, 2.0, 0.75, p)
		var fill: float = 0.25 + 0.70 * TerrainKernel.ss(
				wfield + fp("water_wet_boost") * (float(mol[int(root)]) - 0.5))
		var level: float = sink_h + fill * (top - sink_h)
		var hi: float = TerrainKernel.ss((level - fp("lake_ceil")) / fp("lake_soft"))
		var high_dry: bool = hi > 0.5 and float(mol[int(root)]) < 0.62
		var kind: int = KIND_LAKE
		if float(tmp[int(root)]) > fp("water_dry_temp") or \
				float(mol[int(root)]) < fp("water_dry_moist") or \
				hi > 0.9 or high_dry:
			kind = KIND_DRY
		circles.append({
			"sink": int(root), "n": cells.size(), "spill": spill,
			"level": level, "kind": kind,
		})
		lvl_by_sink[int(root)] = {"level": level, "kind": kind}

	# 落到每格：水位 / kind
	var levels: Array = []
	var kinds: Array = []
	levels.resize(total); kinds.resize(total)
	for k in range(total):
		levels[k] = NAN
		kinds[k] = KIND_NONE
		var c: Variant = lvl_by_sink.get(int(sink_of[k]))
		if c != null:
			var cd: Dictionary = c
			kinds[k] = int(cd["kind"])
			if int(cd["kind"]) == KIND_LAKE and float(h[k]) < float(cd["level"]):
				levels[k] = float(cd["level"])

	return {
		"bx": bx, "bz": bz, "chunk": chunk, "step": step,
		"n": n, "halo": halo, "size": size,
		"h": h, "mol": mol, "A": A, "sink_of": sink_of,
		"level": levels, "kind": kinds, "circles": circles,
	}


static func block(seed: int, bx: int, bz: int, p: Dictionary) -> Dictionary:
	var key: String = "%d:%d:%d" % [seed, bx, bz]
	_lock.lock()
	if _blocks.has(key):
		var cached: Dictionary = _blocks[key]
		_lock.unlock()
		return cached
	_lock.unlock()
	# 在锁外做重活（单个块约 0.2–0.5s），避免阻塞其他采样线程
	var b: Dictionary = analyze_block(seed, bx, bz, p)
	_lock.lock()
	if _blocks.size() > 12:
		_blocks.clear()
	_thresholds.clear()
	_zones.clear()
	_blocks[key] = b
	_lock.unlock()
	return b


static func local(b: Dictionary, x: float, z: float) -> int:
	var halo: int = int(b["halo"])
	var n: int = int(b["n"])
	var i: int = int((x - float(int(b["bx"]) * int(b["chunk"]))) / float(b["step"])) + halo
	var j: int = int((z - float(int(b["bz"]) * int(b["chunk"]))) / float(b["step"])) + halo
	if i >= halo and i < halo + n and j >= halo and j < halo + n:
		return j * int(b["size"]) + i
	return -1


static func thresholds(seed: int, bx: int, bz: int, p: Dictionary) -> Array:
	var key: String = "%d:%d:%d" % [seed, bx, bz]
	_lock.lock()
	if _thresholds.has(key):
		var cached: Array = _thresholds[key]
		_lock.unlock()
		return cached
	_lock.unlock()
	var b: Dictionary = block(seed, bx, bz, p)
	var halo: int = int(b["halo"])
	var n: int = int(b["n"])
	var size: int = int(b["size"])
	var vals: Array = []
	var agrid: Array = b["A"]
	for jj in range(halo, halo + n):
		for ii in range(halo, halo + n):
			vals.append(float(agrid[jj * size + ii]))
	vals.sort()
	var q: float = fp("flow_thr_q")
	var t1: float = float(vals[int(float(vals.size()) * q)])
	var t2: float = float(vals[int(float(vals.size()) * minf(0.999, q + 0.14))])
	var out: Array = [t1, t2]
	_lock.lock()
	_thresholds[key] = out
	_lock.unlock()
	return out


static func a_grid(seed: int, gi: int, gj: int, p: Dictionary) -> float:
	var step: float = fp("step")
	var chunk: int = chunk_size()
	var bx: int = int(floor(float(gi) * step)) / chunk
	var bz: int = int(floor(float(gj) * step)) / chunk
	var b: Dictionary = block(seed, bx, bz, p)
	var ii: int = gi - bx * chunk / int(step) + int(b["halo"])
	var jj: int = gj - bz * chunk / int(step) + int(b["halo"])
	var size: int = int(b["size"])
	if ii >= 0 and ii < size and jj >= 0 and jj < size:
		return float(b["A"][jj * size + ii])
	return 0.0


static func flow_at(seed: int, x: float, z: float, p: Dictionary) -> float:
	var step: float = fp("step")
	var gi: float = x / step
	var gj: float = z / step
	var i0: int = floori(gi)
	var j0: int = floori(gj)
	var fx: float = gi - float(i0)
	var fz: float = gj - float(j0)
	var a00: float = a_grid(seed, i0, j0, p)
	var a10: float = a_grid(seed, i0 + 1, j0, p)
	var a01: float = a_grid(seed, i0, j0 + 1, p)
	var a11: float = a_grid(seed, i0 + 1, j0 + 1, p)
	return a00 * (1.0 - fx) * (1.0 - fz) + a10 * fx * (1.0 - fz) + \
			a01 * (1.0 - fx) * fz + a11 * fx * fz


static func flow_smooth_at(seed: int, x: float, z: float, p: Dictionary) -> float:
	var step: float = fp("step")
	var d: float = fp("smooth_grad_d") * step
	var gx: float = (flow_at(seed, x + d, z, p) - flow_at(seed, x - d, z, p)) / (2.0 * d)
	var gz: float = (flow_at(seed, x, z + d, p) - flow_at(seed, x, z - d, p)) / (2.0 * d)
	var mag: float = sqrt(gx * gx + gz * gz)
	var c: float = flow_at(seed, x, z, p)
	if mag < 1e-9:
		return c
	var tx: float = -gz / mag
	var tz: float = gx / mag
	var reach: float = fp("smooth_reach") * step
	var a: float = flow_at(seed, x + tx * reach, z + tz * reach, p)
	var bb: float = flow_at(seed, x - tx * reach, z - tz * reach, p)
	var wc: float = fp("smooth_w_center")
	return wc * c + 0.5 * (1.0 - wc) * (a + bb)


static func zone_ok(seed: int, x: float, z: float, p: Dictionary) -> bool:
	var chunk: int = chunk_size()
	var bx: int = floori(x) / chunk
	var bz: int = floori(z) / chunk
	var key: String = "%d:%d:%d" % [seed, bx, bz]
	_lock.lock()
	if _zones.has(key):
		var cached: bool = bool(_zones[key])
		_lock.unlock()
		return cached
	_lock.unlock()
	var ok: bool = bool(zone_select(seed, bx, bz, p)[0])
	_lock.lock()
	_zones[key] = ok
	_lock.unlock()
	return ok


static func river_strength(seed: int, x: float, z: float,
		p: Dictionary) -> float:
	var chunk: int = chunk_size()
	if fp("zone_on") and not zone_ok(seed, x, z, p):
		return 0.0
	var bx: int = floori(x) / chunk
	var bz: int = floori(z) / chunk
	var th: Array = thresholds(seed, bx, bz, p)
	var a: float = flow_smooth_at(seed, x, z, p) if fp("smooth_on") > 0.5 else flow_at(seed, x, z, p)
	var t1: float = float(th[0])
	var t2: float = float(th[1])
	if a <= t1 or t2 <= t1:
		return 0.0
	return minf(1.0, (a - t1) / (t2 - t1))


static func water_at(seed: int, x: float, z: float,
		p: Dictionary, base_h: float = NAN) -> Array:
	if not fp("zone_on") or zone_ok(seed, x, z, p):
		var chunk: int = chunk_size()
		var bx: int = floori(x) / chunk
		var bz: int = floori(z) / chunk
		var b: Dictionary = block(seed, bx, bz, p)
		var k: int = local(b, x, z)
		if k >= 0:
			var lvl: float = float(b["level"][k])
			var kind: int = int(b["kind"][k])
			if not is_nan(lvl):
				return [lvl, kind]
			if kind == KIND_DRY:
				return [NAN, KIND_DRY]
	# 调用方（网格烘焙）已经拿到基础高度，直接传进来；否则这里会为每个点
	# 再跑一遍完整内核，只为了判断是不是海面。实测 P0 1089 点约 500ms。
	var h: float = base_h
	if is_nan(h):
		h = TerrainKernel.height(seed, x, z, p)
	if h < fp("sea"):
		return [fp("sea"), KIND_SEA]
	return [NAN, KIND_NONE]


## 独立叠加层：干地形 + 折扣 D8 河网下切。
static func carved_height(seed: int, x: float, z: float,
		base: float, p: Dictionary, strength: float = NAN) -> float:
	if not bool(_cfg["carve_on"]):
		return base
	# 调用方通常还要用 river_strength 着色；允许直接传入避免同点算两遍。
	var s: float = strength
	if is_nan(s):
		s = river_strength(seed, x, z, p)
	if s <= 0.0:
		return base
	var q: Vector2 = TerrainKernel.warp(seed, x, z, p)
	var c: float = TerrainKernel.continent(seed, q.x, q.y, p)
	if c <= 0.0:
		return base
	var land: float = TerrainKernel.ss(c / float(TerrainKernel.P["land_edge"]))
	if land < 0.02:
		return base
	var cl: Array = TerrainKernel.climate(seed, q.x, q.y, p)
	var wet: float = TerrainKernel.ss((float(cl[1]) - fp("carve_dry")) / fp("carve_soft_m"))
	var low: float = TerrainKernel.ss((fp("carve_ceil") - base) / fp("carve_soft_h"))
	var sel: float = wet * low * land
	if sel < 0.01:
		return base
	return base - fp("carve_amp") * s * sel
