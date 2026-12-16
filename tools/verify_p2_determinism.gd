extends SceneTree
## P2 确定性回归：树石与草实例必须只依赖 seed + 世界坐标，不依赖玩家中心/点序号。
## headless 可跑（地形 CPU 回退，确定性路径一致）。

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _step: int = 0
var _fails: int = 0
var _base_version: int = -1
var _sig_a: Dictionary = {}
var _sig_b: Dictionary = {}
var _grass_a: Dictionary = {}
var _grass_b: Dictionary = {}
var _center_a: Vector2 = Vector2.ZERO
var _center_b: Vector2 = Vector2.ZERO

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
	if not _rings_ready():
		return false
	if _scatter == null or not is_instance_valid(_scatter):
		return false
	if bool(_world._decor_busy):
		return false
	if (_world._decor_lists as Dictionary).is_empty():
		return false
	var st: Dictionary = _scatter.stats()
	if bool(st.get("busy", true)) or int(st.get("total", 0)) <= 0:
		return false
	if not bool(st.get("gpu_ready", false)):
		return false
	return int(st.get("gpu_ring_missing", 99)) == 0 and int(st.get("gpu_dense_pending", 99)) == 0

func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	# HighDensityGrass.setup() 在 Main._ready 里才创建 scatter，延迟解析。
	_scatter = null

func _decor_map(center: Vector2) -> Dictionary:
	var out: Dictionary = {}
	for kind: String in ["tree", "rock"]:
		var m: Dictionary = {}
		var buf: PackedFloat32Array = (_world._decor_lists as Dictionary).get(
				kind, PackedFloat32Array()) as PackedFloat32Array
		for k in range(buf.size() / 16):
			var o: int = k * 16
			var x: float = float(buf[o + 9])
			var z: float = float(buf[o + 11])
			var d: float = Vector2(x - center.x, z - center.y).length()
			# 只比较两次视野都完整覆盖的内环，避开中心留空与窗口边界。
			if d < 150.0 or d > 480.0:
				continue
			var sy: float = Vector3(buf[o + 3], buf[o + 4], buf[o + 5]).length()
			var key: String = "%.2f|%.2f" % [x, z]
			# custom = (phase, amp, px-cx, pz-cz)；前两项与中心无关，后两项必须跳过。
			m[key] = "%.4f|%.4f|%.4f" % [sy, buf[o + 12], buf[o + 13]]
		out[kind] = m
	return out

## P1：从四档 GPU 环带的配额纹理读出「当前可见的每格 tier + n0」，再用 CPU 解析配额
## 点集算出该格内容签名。同 (世界格, tier) 在滑格前后必须完全一致——不依赖玩家中心。
func _grass_world_map(_center: Vector2) -> Dictionary:
	var out: Dictionary = {}
	var sc = _scatter
	var rings: Array = sc.get("_gpu_rings")
	var n_tiers: int = int(sc.get("TIER_COUNT"))
	if rings.size() < n_tiers:
		return out
	var cam_cell: Vector2i = sc.get("_gpu_cam_cell")
	for t in range(n_tiers):
		var ring: Dictionary = rings[t]
		var tex: ImageTexture = ring["tex"]
		if tex == null:
			continue
		var data: PackedFloat32Array = ring["data"]
		var cells: Array = ring["cells"]
		if data.size() != cells.size() * 4:
			continue
		for i in range(cells.size()):
			var o := Vector2i(roundi(data[i * 4]), roundi(data[i * 4 + 1]))
			var cell: Vector2i = cam_cell + o
			var n0: int = roundi(data[i * 4 + 2])
			var pts: PackedFloat32Array = sc.call("_runtime_chunk_points_quota", cell, t, {})
			var key: String = "%d,%d|%d" % [cell.x, cell.y, t]
			out[key] = "%d|%d|%d" % [n0, pts.size() / 2, hash(pts)]
	return out


func _compare_grass_world() -> void:
	var common: int = 0
	var bad: int = 0
	for key: String in _grass_a.keys():
		if not _grass_b.has(key):
			continue
		common += 1
		if str(_grass_a[key]) != str(_grass_b[key]):
			bad += 1
	_check(common >= 20, "grass_world_common",
			"跨 64m 滑格后共同世界草株 %d" % common)
	_check(bad == 0, "grass_world_stable",
			"跨 64m 滑格后签名不一致 %d（pack 必须按绝对世界坐标复用）" % bad)


func _compare_decor() -> void:
	for kind: String in ["tree", "rock"]:
		var a: Dictionary = (_sig_a as Dictionary).get(kind, {})
		var b: Dictionary = (_sig_b as Dictionary).get(kind, {})
		var common: int = 0
		var bad: int = 0
		for key: String in a.keys():
			if not b.has(key):
				continue
			common += 1
			if str(a[key]) != str(b[key]):
				bad += 1
		_check(common >= 20, "decor_common_" + kind,
				"两次 recentre 共同世界实例 %d" % common)
		_check(bad == 0, "decor_stable_" + kind,
				"共同实例签名不一致 %d（位置/尺度/相位应只依赖 seed+世界坐标）" % bad)

func _grass_tier_check() -> void:
	var sc = _scatter
	var cell: Vector2i = Vector2i.ZERO
	var found: bool = false
	var c: Vector2 = Vector2(_world._center_committed)
	var tile: float = float(sc.get("tile_size"))
	for j in range(-6, 7):
		for i in range(-6, 7):
			var cc: Vector2i = Vector2i(
					floori((c.x + float(i) * 40.0) / tile),
					floori((c.y + float(j) * 40.0) / tile))
			var pc0: Dictionary = {}
			var pc1: Dictionary = {}
			var p0: PackedFloat32Array = sc._chunk_points(cc, 0, pc0)
			var p1: PackedFloat32Array = sc._chunk_points(cc, 1, pc1)
			if p0.size() >= 200 and p1.size() >= 40:
				cell = cc
				found = true
				break
		if found:
			break
	_check(found, "grass_cell_found", "找到同时有 tier0/tier1 的 cell %s" % str(cell))
	if not found:
		return
	var pts0: PackedFloat32Array = sc._chunk_points(cell, 0, {})
	var pts1: PackedFloat32Array = sc._chunk_points(cell, 1, {})
	var pack0: PackedFloat32Array = sc._pack_points(cell, 0, pts0)
	var pack1: PackedFloat32Array = sc._pack_points(cell, 1, pts1)
	var map0: Dictionary = {}
	var map1: Dictionary = {}
	for pack: Array in [[pack0, map0], [pack1, map1]]:
		var buf: PackedFloat32Array = pack[0]
		var dest: Dictionary = pack[1]
		for k in range(buf.size() / 16):
			var o: int = k * 16
			var key: String = "%.3f|%.3f" % [buf[o + 9], buf[o + 11]]
			var vals: Array = []
			for f in range(14):
				vals.append("%.4f" % buf[o + f])
			dest[key] = vals
	var common: int = 0
	var bad: int = 0
	for key: String in map0.keys():
		if not map1.has(key):
			continue
		common += 1
		if str(map0[key]) != str(map1[key]):
			bad += 1
	_check(common >= 10, "grass_tier_common",
			"tier0/tier1 共同世界草株 %d" % common)
	_check(bad == 0, "grass_tier_stable",
			"跨 tier 姿态/尺度/色调不一致 %d（应按世界坐标 hash）" % bad)

func _process(_delta: float) -> bool:
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _frame > 1800:
		_check(false, "timeout", "状态机超时 frame=%d step=%d" % [_frame, _step])
		return _finish()
	if not _settled():
		return false
	if _step == 0:
		_center_a = Vector2(_world._center_committed)
		_sig_a = _decor_map(_center_a)
		_grass_a = _grass_world_map(_center_a)
		_base_version = int(_world._decor_version)
		# 3 个吸附步约 67.5m，跨过草场 8×8 cell = 64m 量化块，覆盖 B2 滑格路径。
		var moved: Vector2 = _center_a + Vector2(float(_world.center_snap) * 3.0, 0.0)
		# 控制器每帧把 world.center 写回玩家位置，必须同步搬玩家，否则下一帧会被覆盖。
		_player.global_position = Vector3(moved.x, _player.global_position.y, moved.y)
		_world.center = moved
		_world.recentre(true)
		_step = 1
		return false
	if _step == 1:
		if int(_world._decor_version) <= _base_version:
			return false
		_center_b = Vector2(_world._center_committed)
		_sig_b = _decor_map(_center_b)
		_grass_b = _grass_world_map(_center_b)
		_check(_center_b.distance_to(_center_a) >= float(_world.center_snap) * 2.5,
				"center_moved", "中心 %s -> %s" % [str(_center_a), str(_center_b)])
		_compare_decor()
		_compare_grass_world()
		_grass_tier_check()
		return _finish()
	return false

func _finish() -> bool:
	print("P2_VERIFY fail=", _fails, " []")
	quit()
	return true
