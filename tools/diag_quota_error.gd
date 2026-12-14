extends SceneTree
const CoverageField := preload("res://scripts/CoverageField.gd")
## 只读口径：逐 cell 配额误差 max/p95，并按水边 / 群系过渡带分组。
## 不改生成路径；直接复算现有 40×40 拒绝循环，与 CoverageField 预测对照。
## 用法：Godot --headless --path . --script res://tools/diag_quota_error.gd

const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const TILE: float = 8.0
const GRID: int = 40
const SAMPLE_SPAN: int = 7
const SAMPLE_STEP: int = 1

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _done: bool = false
var _pos: Vector3 = Vector3.ZERO


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", 0.4014257)


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _settled() -> bool:
	if not _rings_ready() or _scatter == null or not is_instance_valid(_scatter):
		return false
	if bool(_world._decor_busy):
		return false
	return not bool(_scatter.get("_busy")) and int(_scatter.get("_total")) > 0


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_pos = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)


func _p95(a: Array[float]) -> float:
	if a.is_empty():
		return 0.0
	var s: Array[float] = a.duplicate()
	s.sort()
	return s[mini(int(float(s.size()) * 0.95), s.size() - 1)]


func _stats(name: String, a: Array[float], signed: Array[float]) -> void:
	if a.is_empty():
		print("QUOTA_ERR group=%s n=0" % name)
		return
	var sum: float = 0.0
	var mx: float = 0.0
	var ss: float = 0.0
	for v in a:
		sum += v
		mx = maxf(mx, v)
	for v in signed:
		ss += v
	print("QUOTA_ERR group=%s n=%d mean_abs=%.1f p95_abs=%.1f max_abs=%.1f bias=%+.1f" % [
			name, a.size(), sum / float(a.size()), _p95(a), mx, ss / float(signed.size())])


func _is_water_edge(cx: float, cz: float, seed: int) -> bool:
	var ocean0: bool = bool(TerrainKernel.sample(seed, cx / 4.0, cz / 4.0)["ocean"])
	for d: Vector2 in [Vector2(TILE, 0.0), Vector2(0.0, TILE), Vector2(TILE, TILE)]:
		var s: Dictionary = TerrainKernel.sample(seed, (cx + d.x) / 4.0, (cz + d.y) / 4.0)
		if bool(s["ocean"]) != ocean0:
			return true
		if absf(float(s["h"])) < 6.0:
			return true
	return absf(float(TerrainKernel.sample(seed, cx / 4.0, cz / 4.0)["h"])) < 6.0


func _biome_top2(w: Dictionary) -> Array[float]:
	var vals: Array[float] = []
	for k in w.keys():
		vals.append(float(w[k]))
	vals.sort()
	vals.reverse()
	if vals.is_empty():
		return [0.0, 0.0]
	if vals.size() == 1:
		return [vals[0], 0.0]
	return [vals[0], vals[1]]


func _is_biome_transition(top: float, second: float) -> bool:
	# 过渡带：优势群系不足 1/3，或前两名几乎并列。
	return top < 0.33 or second / maxf(top, 0.001) > 0.90


func _find_coast(seed: int) -> Vector2:
	# 先 64km / 2km 步粗扫找海陆翻转带，再 64m 步细化。
	var origin: Vector2 = Vector2(_pos.x, _pos.z)
	var coarse: float = 2048.0
	var found := Vector2(NAN, NAN)
	for r in range(0, 33):
		for k in range(-r, r + 1):
			for p: Vector2 in [Vector2(k, -r), Vector2(k, r), Vector2(-r, k), Vector2(r, k)]:
				var p0: Vector2 = origin + p * coarse
				var a: Array = TerrainKernel.evaluate(seed, p0.x / 4.0, p0.y / 4.0)
				var b: Array = TerrainKernel.evaluate(seed, (p0.x + coarse) / 4.0, p0.y / 4.0)
				if bool(a[1]) != bool(b[1]):
					found = p0 + Vector2(coarse * 0.5, 0.0)
					break
			if not is_nan(found.x):
				break
		if not is_nan(found.x):
			break
	if is_nan(found.x):
		return found
	var step: float = 64.0
	for r in range(0, 33):
		for k in range(-r, r + 1):
			for p: Vector2 in [Vector2(k, -r), Vector2(k, r), Vector2(-r, k), Vector2(r, k)]:
				var p0: Vector2 = found + p * step
				var a: Array = TerrainKernel.evaluate(seed, p0.x / 4.0, p0.y / 4.0)
				var b: Array = TerrainKernel.evaluate(seed, (p0.x + step) / 4.0, p0.y / 4.0)
				if bool(a[1]) != bool(b[1]):
					return p0 + Vector2(step * 0.5, 0.0)
	return found


func _sample_base(base: Vector2i, seed: int, cell_m: float,
		all_abs: Array[float], all_signed: Array[float],
		water_abs: Array[float], water_signed: Array[float],
		trans_abs: Array[float], trans_signed: Array[float],
		calm_abs: Array[float], calm_signed: Array[float]) -> int:
	var n: int = 0
	for dz in range(-SAMPLE_SPAN, SAMPLE_SPAN + 1, SAMPLE_STEP):
		for dx in range(-SAMPLE_SPAN, SAMPLE_SPAN + 1, SAMPLE_STEP):
			var c: Vector2i = base + Vector2i(dx, dz)
			var ox: float = float(c.x) * TILE
			var oz: float = float(c.y) * TILE
			var hits: int = 0
			for j in range(GRID):
				for i in range(GRID):
					var h1: float = TerrainKernel.hash2(c.x * GRID + i, c.y * GRID + j, seed + 501)
					var h2: float = TerrainKernel.hash2(c.x * GRID + i, c.y * GRID + j, seed + 502)
					var px: float = ox + (float(i) + 0.15 + h1 * 0.7) * cell_m
					var pz: float = oz + (float(j) + 0.15 + h2 * 0.7) * cell_m
					var cover: float = _scatter._rt_density(px, pz)
					var keep: float = TerrainKernel.hash2(int(round(px * 10.0)),
							int(round(pz * 10.0)), seed + 503)
					if keep <= cover:
						hits += 1
			var gd: float = float(CoverageField.sample(c.x, c.y, seed)["grass_density"])
			var pred: int = int(round(gd * float(GRID * GRID)))
			var signed_err: float = float(pred - hits)
			var abs_err: float = absf(signed_err)
			all_abs.append(abs_err)
			all_signed.append(signed_err)
			var center: Vector2 = CoverageField.world_center(c.x, c.y)
			var sample: Dictionary = TerrainKernel.sample(seed, center.x / 4.0, center.y / 4.0)
			var top2: Array[float] = _biome_top2(sample.get("weights", {}))
			if _is_water_edge(center.x, center.y, seed):
				water_abs.append(abs_err)
				water_signed.append(signed_err)
			elif _is_biome_transition(top2[0], top2[1]):
				trans_abs.append(abs_err)
				trans_signed.append(signed_err)
			else:
				calm_abs.append(abs_err)
				calm_signed.append(signed_err)
			n += 1
	return n


func _run() -> void:
	# 密度场用的是世界 seed；scatter.seed 只用于位置/姿态 hash，二者不能混。
	var seed: int = int(_world.seed)
	var cell_m: float = TILE / float(GRID)
	var bases: Array[Vector2i] = [
		Vector2i(floori(_pos.x / TILE), floori(_pos.z / TILE))]
	var coast: Vector2 = _find_coast(seed)
	if not is_nan(coast.x):
		bases.append(Vector2i(floori(coast.x / TILE), floori(coast.y / TILE)))
		print("QUOTA_ERR coast_base=", coast)
	var all_abs: Array[float] = []
	var all_signed: Array[float] = []
	var water_abs: Array[float] = []
	var water_signed: Array[float] = []
	var trans_abs: Array[float] = []
	var trans_signed: Array[float] = []
	var calm_abs: Array[float] = []
	var calm_signed: Array[float] = []
	var n_cells: int = 0
	for base: Vector2i in bases:
		n_cells += _sample_base(base, seed, cell_m, all_abs, all_signed,
				water_abs, water_signed, trans_abs, trans_signed, calm_abs, calm_signed)
	print("QUOTA_ERR cells=%d candidates_per_cell=%d" % [n_cells, GRID * GRID])
	_stats("all", all_abs, all_signed)
	_stats("water_edge", water_abs, water_signed)
	_stats("biome_transition", trans_abs, trans_signed)
	_stats("calm", calm_abs, calm_signed)


func _finish() -> void:
	print("QUOTA_ERR done")
	quit()
	_done = true


func _process(_delta: float) -> bool:
	if _done:
		return false
	_frame += 1
	if _frame == 1:
		_place()
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _frame < 20 or not _settled():
		return false
	_run()
	_finish()
	return true
