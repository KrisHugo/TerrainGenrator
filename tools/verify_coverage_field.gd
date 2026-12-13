extends SceneTree
const CoverageField := preload("res://scripts/CoverageField.gd")
## 第 1 步验收：CoverageField 纯函数零接入。
##  1) 与现有 _build_density_grid 同 seed 对照（相关性 / 均值比）；
##  2) 3 步吸附平移后，同一批绝对世界格的六项签名必须逐字一致。
## headless 可跑。

const TILE: float = 8.0
const SAMPLE_STEP: int = 2          # 以 8m 格计，16m 取样
const SAMPLE_SPAN: int = 6          # 13×13 = 169 个世界格

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _step: int = 0
var _fails: int = 0
var _cells: Array[Vector2i] = []
var _sig_a: Array[String] = []
var _sig_b: Array[String] = []
var _ref_a: Array[float] = []
var _cov: Array[float] = []
var _seed: int = 0


func _check(ok: bool, name: String, detail: String) -> void:
	if ok:
		print("PASS ", name, " : ", detail)
	else:
		_fails += 1
		print("FAIL ", name, " : ", detail)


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


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", 0.4014257)


func _place() -> void:
	var spawn := Vector2(-94000.0, 170800.0)
	var gy: float = _world.ground_height(spawn.x, spawn.y)
	_player.global_position = Vector3(spawn.x, maxf(gy, _world.sea) + 1.8, spawn.y)
	_world.center = spawn
	_world.recentre(true)


func _pearson(a: Array[float], b: Array[float]) -> float:
	var n: int = mini(a.size(), b.size())
	if n < 3:
		return 0.0
	var ma: float = 0.0
	var mb: float = 0.0
	for i in range(n):
		ma += a[i]
		mb += b[i]
	ma /= float(n)
	mb /= float(n)
	var sa: float = 0.0
	var sb: float = 0.0
	var sab: float = 0.0
	for i in range(n):
		var da: float = a[i] - ma
		var db: float = b[i] - mb
		sa += da * da
		sb += db * db
		sab += da * db
	if sa <= 0.0 or sb <= 0.0:
		return 0.0
	return sab / sqrt(sa * sb)


func _sample_cells() -> void:
	_cells.clear()
	var c: Vector2 = Vector2(_world._center_committed)
	var base: Vector2i = Vector2i(floori(c.x / TILE), floori(c.y / TILE))
	for dz in range(-SAMPLE_SPAN, SAMPLE_SPAN + 1):
		for dx in range(-SAMPLE_SPAN, SAMPLE_SPAN + 1):
			_cells.append(base + Vector2i(dx * SAMPLE_STEP, dz * SAMPLE_STEP))


func _collect(which: int) -> void:
	var sigs: Array[String] = []
	for cell: Vector2i in _cells:
		sigs.append(CoverageField.signature(cell.x, cell.y, _seed))
		if which == 0:
			var p: Vector2 = CoverageField.world_center(cell.x, cell.y)
			_ref_a.append(_scatter._rt_density(p.x, p.y))
			_cov.append(float(CoverageField.sample(cell.x, cell.y, _seed)["grass_density"]))
	if which == 0:
		_sig_a = sigs
	else:
		_sig_b = sigs


func _compare_density() -> void:
	var sum_ref: float = 0.0
	var sum_cov: float = 0.0
	for i in range(_ref_a.size()):
		sum_ref += _ref_a[i]
		sum_cov += _cov[i]
	var mean_ref: float = sum_ref / float(maxi(_ref_a.size(), 1))
	var mean_cov: float = sum_cov / float(maxi(_cov.size(), 1))
	var r: float = _pearson(_ref_a, _cov)
	print("COVERAGE ref_mean=%.4f coverage_mean=%.4f ratio=%.3f pearson=%.3f" % [
			mean_ref, mean_cov, mean_cov / maxf(mean_ref, 0.0001), r])
	var ratio: float = mean_cov / maxf(mean_ref, 0.0001)
	_check(r >= 0.85 and ratio >= 0.95 and ratio <= 1.15,
			"coverage_matches_density_grid",
			"pearson=%.3f, ratio=%.3f（不得降可见密度）" % [r, ratio])


func _process(_delta: float) -> bool:
	_frame += 1
	if _frame > 1800:
		_check(false, "timeout", "frame=%d step=%d" % [_frame, _step])
		return _finish()
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _frame == 1:
		_place()
	if not _settled():
		return false
	if _step == 0:
		_seed = int(_world.seed)
		_sample_cells()
		_collect(0)
		_compare_density()
		var moved: Vector2 = Vector2(_world._center_committed.x
				+ float(_world.center_snap) * 3.0, _world._center_committed.y)
		_player.global_position = Vector3(moved.x, _player.global_position.y, moved.y)
		_world.center = moved
		_world.recentre(true)
		_step = 1
		return false
	if _step == 1:
		if not _settled():
			return false
		_collect(1)
		var bad: int = 0
		for i in range(_sig_a.size()):
			if str(_sig_a[i]) != str(_sig_b[i]):
				bad += 1
		_check(_cells.size() >= 100, "coverage_sample_count",
				"世界格 %d" % _cells.size())
		_check(bad == 0, "coverage_translation_invariant",
				"3 步平移后签名不一致 %d/%d" % [bad, _sig_a.size()])
		return _finish()
	return false


func _finish() -> bool:
	print("COVERAGE_VERIFY fail=", _fails, " []")
	quit()
	return true
