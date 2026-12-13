extends SceneTree
## P5 连片草地回归工具：产出近景/跨距/昼夜/风摆序列 + 实例数与确定性签名。
## 用法：Godot --path . --script res://tools/regress_grass_field.gd --resolution 960x540
## 输出：baseline/grass_field/*.png + grass_field_data.txt

const BASE := "E:/GodotProjects/TerrainGenrator/baseline/grass_field"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
var _main: Node
var _player
var _world
var f: int = 0
var _phase: int = 0
var _settle_at: int = 0
var _shot_i: int = 0
var _center_ws: Vector3 = Vector3.ZERO
var _lines: Array = []
var _shots: Array = []
var _wait_shot: String = ""


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(BASE)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_world = _main.get_node("TerrainWorld")
	_player.set("_yaw", deg_to_rad(45.0))
	_player.set("_pitch", deg_to_rad(-8.0))
	# 前两张固定机位只差时间（相机不动），用来肉眼/像素证明风摆在走。
	_shots = [
		{"name": "00_wind_a", "dist": 26.0, "yaw": 45.0, "pitch": -8.0, "eye": 2.0, "theme": "day", "move": true},
		{"name": "01_wind_b", "dist": 26.0, "yaw": 45.0, "pitch": -8.0, "eye": 2.0, "theme": "day", "move": false},
		{"name": "02_wide_day", "dist": 70.0, "yaw": 62.0, "pitch": -18.0, "eye": 8.0, "theme": "day", "move": true},
		{"name": "03_dusk", "dist": 34.0, "yaw": 45.0, "pitch": -8.0, "eye": 2.0, "theme": "dusk", "move": true},
		{"name": "04_night", "dist": 34.0, "yaw": 45.0, "pitch": -8.0, "eye": 2.0, "theme": "night", "move": true},
		{"name": "05_dist120", "dist": 120.0, "yaw": 45.0, "pitch": -7.0, "eye": 3.0, "theme": "day", "move": true},
		{"name": "06_dist260", "dist": 260.0, "yaw": 45.0, "pitch": -7.0, "eye": 3.0, "theme": "day", "move": true},
		{"name": "07_debug", "dist": 34.0, "yaw": 45.0, "pitch": -8.0, "eye": 2.0, "theme": "day", "move": true, "debug": 6},
	]
	print("FIELD ready")


func _scene_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return int(_world._last_grass_field_count) > 0


func _shot(name: String) -> void:
	root.get_viewport().get_texture().get_image().save_png(BASE + "/" + name + ".png")


func _find_dense() -> Vector3:
	var best: float = -1.0
	var bx: float = SPAWN.x
	var bz: float = SPAWN.z
	for j in range(-14, 15):
		for i in range(-14, 15):
			var wx: float = SPAWN.x + float(i) * 45.0
			var wz: float = SPAWN.z + float(j) * 45.0
			var h: float = _world.ground_height(wx, wz)
			if is_nan(h) or h < _world.sea + 18.0 or h > _world.sea + 600.0:
				continue
			var hx: float = _world.ground_height(wx + 30.0, wz)
			var hz: float = _world.ground_height(wx, wz + 30.0)
			if is_nan(hx) or is_nan(hz) or absf(hx - h) > 25.0 or absf(hz - h) > 25.0:
				continue
			var c: float = _world._grass_cover(wx, wz)
			if c > best:
				best = c
				bx = wx
				bz = wz
	print("FIELD dense center=", Vector2(bx, bz), " cover=", best)
	return Vector3(bx, 0.0, bz)


func _place(cfg: Dictionary) -> void:
	if bool(cfg.get("move", true)):
		_center_ws = _find_dense()
	var dist: float = float(cfg["dist"])
	var yaw_r: float = deg_to_rad(float(cfg["yaw"]))
	var px: float = _center_ws.x - cos(yaw_r) * dist
	var pz: float = _center_ws.z - sin(yaw_r) * dist
	var h: float = _world.ground_height(px, pz)
	if is_nan(h) or h < _world.sea:
		h = _world.sea
	_player.global_position = Vector3(px, h + float(cfg["eye"]), pz)
	_player.set("_yaw", yaw_r)
	_player.set("_pitch", deg_to_rad(float(cfg["pitch"])))
	_world.center = Vector2(_center_ws.x, _center_ws.z)
	_world.recentre(true)
	_main.call("_apply_theme", str(cfg["theme"]))
	_world.set_debug_view(int(cfg.get("debug", 0)))
	_wait_shot = str(cfg["name"])
	_settle_at = f + 24
	_phase = 1


func _record(tag: String) -> void:
	var root: Node = _world.get_node("GrassField")
	var total: int = 0
	var chunks: int = 0
	if root != null:
		for c: Node in root.get_children():
			if c is MultiMeshInstance3D and (c as MultiMeshInstance3D).multimesh != null:
				chunks += 1
				total += (c as MultiMeshInstance3D).multimesh.instance_count
	var line: String = "%s field=%d chunks=%d decor=%d" % [
		tag, total, chunks, int(_world._last_decor_count)]
	_lines.append(line)
	print("FIELD ", line)


func _field_sig() -> Array:
	var out: Array = []
	var root: Node = _world.get_node("GrassField")
	if root == null:
		return out
	var names: Array = []
	for c: Node in root.get_children():
		if c is MultiMeshInstance3D:
			names.append(str(c.name))
	names.sort()
	for name: String in names.slice(0, 8):
		var c: Node = root.get_node(name)
		var mm: MultiMesh = (c as MultiMeshInstance3D).multimesh
		for k in range(mini(mm.instance_count, 4)):
			var cd: Color = mm.get_instance_custom_data(k)
			var tr: Transform3D = mm.get_instance_transform(k)
			out.append("%.4f,%.4f,%.4f,%.4f" % [cd.r, cd.g, cd.b, tr.origin.x])
	return out


func _finish() -> void:
	var cc: Vector2 = _world.center
	var sig1: Array = []
	var sig2: Array = []
	_world._rebuild_grass_field(cc.x, cc.y)
	sig1 = _field_sig()
	_world._rebuild_grass_field(cc.x, cc.y)
	sig2 = _field_sig()
	var match1: bool = sig1.size() == sig2.size() and sig1.size() > 0
	if match1:
		for k in range(sig1.size()):
			if str(sig1[k]) != str(sig2[k]):
				match1 = false
				break
	var verdict: String = "ok" if match1 else "MISMATCH"
	_lines.append("determinism=%s samples=%d" % [verdict, sig1.size()])
	print("FIELD determinism=", verdict, " samples=", sig1.size())
	var fp: FileAccess = FileAccess.open(BASE + "/grass_field_data.txt", FileAccess.WRITE)
	if fp != null:
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.close()
	print("FIELD done")
	quit()


func _process(_delta: float) -> bool:
	f += 1
	if _phase == 0:
		if f >= 300 and _scene_ready():
			_place(_shots[0])
			_shot_i = 1
		return false
	if _phase == 1:
		if f >= _settle_at and _scene_ready():
			if not _wait_shot.is_empty():
				_shot(_wait_shot)
				_record(_wait_shot)
				_wait_shot = ""
			if _shot_i < _shots.size():
				_place(_shots[_shot_i])
				_shot_i += 1
			else:
				_phase = 2
				_settle_at = f + 12
		return false
	if _phase == 2 and f >= _settle_at:
		_finish()
		return true
	return false
