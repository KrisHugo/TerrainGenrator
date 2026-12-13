extends SceneTree
## P1-2 草场增量重建回归：验证同中心 / 小位移 chunk 复用、世界锚定、换 seed 全清。
## 用法：Godot --headless --path . --script res://tools/verify_p1_grass_field.gd
## 输出：baseline/p1_grass_field/p1_grass_field_report.txt

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/p1_grass_field"
const SPAWN := Vector2(-94000.0, 170800.0)

var _main: Node
var _world: Node
var _f: int = 0
var _step: int = -1
var _wait: int = 0
var _ready_streak: int = 0
var _lines: Array[String] = []
var _fails: Array[String] = []
var _snap0: Dictionary = {}
var _snap1: Dictionary = {}
var _snap2: Dictionary = {}
var _snap3: Dictionary = {}
var _center: Vector2 = SPAWN
var _seed0: int = 0
var _k0: Array = []


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_seed0 = int(_world.seed)
	print("P1FIELD ready")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _field_ready() -> bool:
	return int(_world._field_task) < 0 and _world._field_upload.is_empty()


func _find_dense() -> Vector2:
	var best: float = -1.0
	var b: Vector2 = SPAWN
	for j in range(-10, 11):
		for i in range(-10, 11):
			var wx: float = SPAWN.x + float(i) * 45.0
			var wz: float = SPAWN.y + float(j) * 45.0
			var h: float = _world.ground_height(wx, wz)
			if is_nan(h) or h < _world.sea + 18.0 or h > _world.sea + 600.0:
				continue
			var c: float = _world._grass_cover(wx, wz)
			if c > best:
				best = c
				b = Vector2(wx, wz)
	print("P1FIELD dense center=", b, " cover=", best)
	return b


func _snapshot() -> Dictionary:
	var out: Dictionary = {}
	var field_root: Node = _world.get_node("GrassField")
	if field_root == null:
		return out
	for c: Node in field_root.get_children():
		if not (c is MultiMeshInstance3D):
			continue
		var mmi: MultiMeshInstance3D = c as MultiMeshInstance3D
		var mm: MultiMesh = mmi.multimesh
		if mm == null:
			continue
		var sig: Array = []
		for k in range(mini(mm.instance_count, 3)):
			var cd: Color = mm.get_instance_custom_data(k)
			var tr: Transform3D = mm.get_instance_transform(k)
			sig.append("%.4f,%.4f,%.4f,%.4f,%.4f" % [
				cd.r, cd.g, cd.b, cd.a, tr.origin.x])
		out[str(c.name)] = {
			"id": c.get_instance_id(), "n": int(mm.instance_count), "sig": sig,
		}
	return out


func _keys(s: Dictionary) -> Array:
	var a: Array = s.keys()
	a.sort()
	return a


func _reused(s0: Dictionary, s1: Dictionary, keys: Array) -> int:
	var n: int = 0
	for k: String in keys:
		if s0.has(k) and s1.has(k) and int(s0[k]["id"]) == int(s1[k]["id"]):
			n += 1
	return n


func _sig_equal(s0: Dictionary, s1: Dictionary, keys: Array) -> bool:
	for k: String in keys:
		if not s0.has(k) or not s1.has(k):
			continue
		if int(s0[k]["n"]) != int(s1[k]["n"]):
			return false
		var a: Array = s0[k]["sig"]
		var b: Array = s1[k]["sig"]
		if a.size() != b.size():
			return false
		for i in range(a.size()):
			if str(a[i]) != str(b[i]):
				return false
	return true


func _check(ok: bool, label: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + label + " : " + detail)
	if not ok:
		_fails.append(label)


func _rebuild() -> void:
	_world.call("_rebuild_grass_field", _center.x, _center.y)
	_wait = _f + 4
	_ready_streak = 0


func _process(_delta: float) -> bool:
	_f += 1
	if _f < 8:
		return false

	if _step == -1:
		if not _rings_ready() or not _field_ready():
			return false
		_world.call("set_external_grass", false)  # P5 内置草场需关掉外部高密度草海
		_center = _find_dense()
		_world.center = _center
		_world.recentre(true)
		_step = 0
		return false

	if _wait > 0:
		if _f < _wait:
			return false
		_wait = 0
	if not _rings_ready() or not _field_ready():
		return false
	_ready_streak += 1
	if _ready_streak < 6:
		return false

	if _step == 0:
		_snap0 = _snapshot()
		if _snap0.is_empty():
			print("P1FIELD diag task=", _world._field_task,
				" result=", _world._field_result.size(),
				" upload=", _world._field_upload.size(),
				" pending=", _world._field_pending_keys.size(),
				" active=", _world._field_active_keys.size(),
				" depth_rings=", str(_world._depth_rings.keys()),
				" count=", _world._last_grass_field_count,
				" ext=", _world.external_grass_active)
			_step = 99  # 该点无草，直接报失败收尾
			_check(false, "field_populated", "草场 chunk 数为 0")
			_finish()
			return true
		_k0 = _keys(_snap0)
		print("P1FIELD base chunks=", _k0.size(), " first=", str(_k0[0]))
		_center = Vector2(_world._center_committed.x, _world._center_committed.y)
		_rebuild()
		_step = 1
		return false

	if _step == 1:
		_snap1 = _snapshot()
		var k1: Array = _keys(_snap1)
		var same_keys: bool = k0_equals(_k0, k1)
		_check(same_keys, "same_center_keys", "同中心 chunk 键集合不变 %d" % k1.size())
		_check(_reused(_snap0, _snap1, k1) == k1.size(),
			"same_center_reuse", "同中心 MultiMesh 节点全部复用 %d/%d" % [
				_reused(_snap0, _snap1, k1), k1.size()])
		_check(_sig_equal(_snap0, _snap1, k1), "same_center_determinism",
			"同中心实例签名一致")
		_center += Vector2(40.0, 0.0)
		_rebuild()
		_step = 2
		return false

	if _step == 2:
		_snap2 = _snapshot()
		var ks0: Array = _keys(_snap0)
		var ks2: Array = _keys(_snap2)
		var common: Array = []
		for k: String in ks0:
			if ks2.has(k):
				common.append(k)
		var reuse: int = _reused(_snap0, _snap2, common)
		_check(not common.is_empty() and float(reuse) / float(common.size()) > 0.5,
			"small_move_reuse", "右移 40m 公共 chunk 复用率 %.0f%% (%d/%d)" % [
				float(reuse) / maxf(float(common.size()), 1.0) * 100.0,
				reuse, common.size()])
		_check(_sig_equal(_snap0, _snap2, common), "small_move_world_anchor",
			"公共 chunk 实例签名不随 recentre 改变（世界锚定）")
		_world.seed = _seed0 + 991
		_rebuild()
		_step = 3
		return false

	if _step == 3:
		_snap3 = _snapshot()
		var ks3: Array = _keys(_snap3)
		var common_seed: Array = []
		for k: String in ks3:
			if _keys(_snap2).has(k):
				common_seed.append(k)
		var reused_after_seed: int = _reused(_snap2, _snap3, common_seed)
		_check(reused_after_seed == 0, "seed_change_full_clear",
			"换 seed 后节点全部重建，复用数=%d" % reused_after_seed)
		_finish()
		return true

	return false


func k0_equals(a: Array, b: Array) -> bool:
	if a.size() != b.size():
		return false
	for i in range(a.size()):
		if str(a[i]) != str(b[i]):
			return false
	return true


func _finish() -> void:
	for ln: String in _lines:
		print("P1FIELD ", ln)
	var fp: FileAccess = FileAccess.open(OUT + "/p1_grass_field_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("P1-2 草场增量重建回归\n\n")
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.store_string("\n总判定: " + ("通过" if _fails.is_empty() else "失败") + "\n")
		fp.close()
	print("P1FIELD_VERIFY fail=%d %s" % [_fails.size(), str(_fails)])
	quit(0 if _fails.is_empty() else 1)
