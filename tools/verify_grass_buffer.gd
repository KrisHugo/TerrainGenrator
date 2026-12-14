extends SceneTree
## 校验「整块 buffer 提交」的布局契约（只读）。
##
## 现在四档草的实例数据只有一份真相：行主序的 _tier_buf，直接喂给
## MultiMesh.buffer。列主序的 pack（right / up*s / forward + pos + custom）
## 在写入时转置一次。转置写错不会崩、也不会被确定性测试发现（那个读的是 pack），
## 只会让草躺倒或叠在一起，所以单独锁一条：写进 MultiMesh 的实例必须等于
## pack 的转置。
##
## 断言对象是 MultiMesh.buffer 本身（真正喂显卡的那块），不是
## get_instance_transform()：后者读的是引擎内部的镜像缓存，只要中途发生过一次
## instance_count 变更就会被清成零 —— 同一份代码时会 0 fail、时全 fail（实测），
## 拿它当判据等于在测缓存的时序而不是数据。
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
	var dirty: Array = _scatter.get("_tier_dirty")
	var tiers_checked: Dictionary = {}
	for cell: Vector2i in cell_slots.keys():
		var rec: Dictionary = cell_slots[cell]
		var tier: int = int(rec["tier"])
		if tiers_checked.has(tier):
			continue
		# 提交必须真的发生过：还有脏档就说明这一档没上屏，比数据错更严重。
		if bool(dirty[tier]):
			_fail += 1
			print("BUFFER FAIL not_flushed tier=%d（收尾帧应已提交）" % tier)
		var packs: Dictionary = pack_all.get(cell, {})
		if not packs.has(tier):
			continue          # 这一格的新档还在 worker 里，跳过
		var pack: PackedFloat32Array = packs[tier]
		var slots: PackedInt32Array = rec["slots"]
		var n: int = mini(slots.size(), 40)     # 每档抽 40 株足够
		var got_all: PackedFloat32Array = (mm[tier] as MultiMesh).buffer
		for k in range(n):
			var s: int = slots[k]
			var src: int = k * 16
			var dst: int = s * 16
			_checked += 1
			# 行主序 12 个基向量位：row 0/1/2 = right/up*s/forward 的三分量，
			# row 3 = 平移；pack 是列主序（每行 3 个分量连排）。
			var bad: String = ""
			for f in range(12):
				var row: int = f / 4
				var col: int = f % 4
				var want: float = pack[src + (col * 3 + row) if row < 3 else (9 + col)]
				if absf(got_all[dst + f] - want) > 0.002:
					bad = "row%d=%.3f want=%.3f" % [f, got_all[dst + f], want]
					break
			if bad == "":
				for f in range(4):
					if absf(got_all[dst + 12 + f] - pack[src + 12 + f]) > 0.002:
						bad = "custom%d=%.3f want=%.3f" % [f, got_all[dst + 12 + f], pack[src + 12 + f]]
						break
			if bad != "":
				_fail += 1
				if _fail <= 3:
					print("BUFFER FAIL tier=%d slot=%d %s" % [tier, s, bad])
		tiers_checked[tier] = true
		if tiers_checked.size() == 4:
			break
	print("BUFFER tiers=%s" % str(tiers_checked.keys()))
