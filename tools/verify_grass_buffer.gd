extends SceneTree
## 校验「整块 buffer 提交」的布局契约（只读）。
##
## 现在四档草的实例数据只有一份真相：行主序的 _tier_buf，直接喂给
## MultiMesh.buffer。列主序的 pack（right / up*s / forward + pos + custom）
## 在写入时转置一次。转置写错不会崩、也不会被确定性测试发现（那个读的是 pack），
## 只会让草躺倒或叠在一起，所以单独锁一条：写进 MultiMesh 的实例必须等于
## pack 的转置。
##
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/verify_grass_buffer.gd

const SPAWN := Vector3(-94000.0, 0.0, 170800.0)

var _main: Node
var _world
var _scatter
var _frame: int = 0
var _fail: int = 0
var _checked: int = 0
var _done: bool = false
var _settle: int = 0


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")


func _process(_delta: float) -> bool:
	if _done:
		return true
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		return false
	if _world == null:
		return false
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_main.get_node("Player").global_position = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_world.center = Vector2(SPAWN.x, SPAWN.z)
	_world.recentre()
	# 等整轮落地并稳定几帧
	if bool(_scatter.get("_busy")) or int(_scatter.get("_total")) <= 0:
		_settle = 0
		return false
	_settle += 1
	if _settle < 8:
		return false
	_check_all()
	_done = true
	print("BUFFER_VERIFY checked=%d fail=%d %s" % [
		_checked, _fail, "[]" if _fail == 0 else "[见上方 FAIL]"])
	return true


func _check_all() -> void:
	var mm: Array = _scatter.get("_mm")
	var pack_all: Dictionary = _scatter.get("_cell_pack")
	var cell_slots: Dictionary = _scatter.get("_cell_slots")
	var buf_all: Array = _scatter.get("_tier_buf")
	var tiers_checked: Dictionary = {}
	for cell: Vector2i in cell_slots.keys():
		var rec: Dictionary = cell_slots[cell]
		var tier: int = int(rec["tier"])
		if tiers_checked.has(tier):
			continue
		var packs: Dictionary = pack_all.get(cell, {})
		if not packs.has(tier):
			continue          # 这一格的新档还在 worker 里，跳过
		var pack: PackedFloat32Array = packs[tier]
		var slots: PackedInt32Array = rec["slots"]
		var n: int = mini(slots.size(), 40)     # 每档抽 40 株足够
		var multimesh: MultiMesh = mm[tier]
		var buf: PackedFloat32Array = buf_all[tier]
		for k in range(n):
			var s: int = slots[k]
			var src: int = k * 16
			var got: Transform3D = multimesh.get_instance_transform(s)
			var want: Transform3D = Transform3D(
				Basis(
					Vector3(pack[src], pack[src + 1], pack[src + 2]),
					Vector3(pack[src + 3], pack[src + 4], pack[src + 5]),
					Vector3(pack[src + 6], pack[src + 7], pack[src + 8])),
				Vector3(pack[src + 9], pack[src + 10], pack[src + 11]))
			var got_c: Color = multimesh.get_instance_custom_data(s)
			var want_c: Color = Color(pack[src + 12], pack[src + 13], pack[src + 14], pack[src + 15])
			_checked += 1
			if not _near(got.origin, want.origin) or not _near(got.basis.x, want.basis.x) \
					or not _near(got.basis.y, want.basis.y) or not _near(got.basis.z, want.basis.z):
				_fail += 1
				if _fail <= 3:
					print("BUFFER FAIL tier=%d slot=%d origin %s vs %s" % [tier, s, str(got.origin), str(want.origin)])
			if absf(got_c.r - want_c.r) > 0.002 or absf(got_c.g - want_c.g) > 0.002:
				_fail += 1
				if _fail <= 3:
					print("BUFFER FAIL custom tier=%d slot=%d %s vs %s" % [tier, s, str(got_c), str(want_c)])
			# 顺带核对缓冲行本身（提交前的那份真相）
			var bd: int = s * 16
			if absf(buf[bd + 3] - pack[src + 9]) > 0.002 or absf(buf[bd + 1] - pack[src + 3]) > 0.002:
				_fail += 1
				if _fail <= 3:
					print("BUFFER FAIL raw tier=%d slot=%d row3=%.3f want=%.3f" % [tier, s, buf[bd + 3], pack[src + 9]])
		tiers_checked[tier] = true
		if tiers_checked.size() == 4:
			break
	print("BUFFER tiers=%s" % str(tiers_checked.keys()))


func _near(a: Vector3, b: Vector3) -> bool:
	return absf(a.x - b.x) < 0.01 and absf(a.y - b.y) < 0.01 and absf(a.z - b.z) < 0.01
