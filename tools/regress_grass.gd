extends SceneTree
## P4-A 草地回归工具：产出密度直方图 / 跨距淡出序列 / 时域稳定序列。
## 用法：Godot --path . --script res://tools/regress_grass.gd --resolution 960x540
## 输出：baseline/grass/ 下的 PNG 序列 + grass_data.txt（实例数/确定性签名）

const BASE := "E:/GodotProjects/TerrainGenrator/baseline/grass"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
var _main: Node
var _player
var _world
var f: int = 0
var _phase: int = 0
var _settle_at: int = 0
var _step: int = 0
var _lines: Array = []


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(BASE)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_world = _main.get_node("TerrainWorld")
	print("GRASS ready")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _shot(name: String) -> void:
	root.get_viewport().get_texture().get_image().save_png(BASE + "/" + name + ".png")


func _find_dense() -> Vector3:
	var best: float = 0.0
	var bx: float = SPAWN.x
	var bz: float = SPAWN.z
	for j in range(-12, 13):
		for i in range(-12, 13):
			var wx: float = SPAWN.x + float(i) * 40.0
			var wz: float = SPAWN.z + float(j) * 40.0
			var h: float = _world.ground_height(wx, wz)
			if is_nan(h) or h < _world.sea + 4.0:
				continue
			var d: float = _world._decor_density(wx, wz)
			if d > best:
				best = d
				bx = wx
				bz = wz
	return Vector3(bx, 0.0, bz)


func _place_around(center: Vector3, dist: float, yaw: float, pitch: float, name: String) -> void:
	var px: float = center.x - cos(deg_to_rad(yaw)) * dist
	var pz: float = center.z - sin(deg_to_rad(yaw)) * dist
	var h: float = _world.ground_height(px, pz)
	_player.global_position = Vector3(px, maxf(h, _world.sea) + 1.9, pz)
	_player.set("_yaw", deg_to_rad(yaw))
	_player.set("_pitch", deg_to_rad(pitch))
	if dist > 24.0:
		_world.center = Vector2(center.x, center.z)
		_world.recentre(true)
	_wait_shot = name
	_settle_at = f + 18


var _wait_shot: String = ""


func _record_stats(tag: String) -> void:
	var d: Node = _world.get_node("Decorations")
	var grass_count: int = 0
	var kinds: Dictionary = {}
	for c: Node in d.get_children():
		if c is MultiMeshInstance3D and not str(c.name).contains("Outline"):
			var n: String = "other"
			if c.multimesh.instance_count > 1500:
				n = "grass"
			elif c.multimesh.instance_count > 200:
				n = "rock"
			else:
				n = "tree"
			var prev: int = int(kinds.get(n, 0))
			kinds[n] = maxi(prev, c.multimesh.instance_count)
			if n == "grass":
				grass_count = maxi(grass_count, c.multimesh.instance_count)
	var line: String = "%s grass=%d rock=%d tree=%d total=%d" % [
		tag, grass_count, int(kinds.get("rock", 0)), int(kinds.get("tree", 0)), _world._last_decor_count]
	_lines.append(line)
	print("GRASS ", line)


func _grass_sig() -> Array:
	var out: Array = []
	var d: Node = _world.get_node("Decorations")
	for c: Node in d.get_children():
		if c is MultiMeshInstance3D and not str(c.name).contains("Outline") and c.multimesh.instance_count > 1500:
			var mm: MultiMesh = (c as MultiMeshInstance3D).multimesh
			var n: int = mini(mm.instance_count, 32)
			for k in range(n):
				var cd: Color = mm.get_instance_custom_data(k)
				var tr: Transform3D = mm.get_instance_transform(k)
				out.append("%.4f,%.4f,%.4f" % [cd.r, cd.b, tr.origin.x])
			break
	return out


func _process(_delta: float) -> bool:
	f += 1
	if _phase == 0:
		if f >= 340 and _rings_ready():
			var center: Vector3 = _find_dense()
			_place_around(center, 42.0, 45.0, -10.0, "01_near")
			_phase = 1
		return false
	if _phase == 1:  # 等待摆位就绪
		if f >= _settle_at and _rings_ready():
			if not _wait_shot.is_empty():
				_shot(_wait_shot)
				print("GRASS shot ", _wait_shot)
				_record_stats(_wait_shot)
				_wait_shot = ""
			_step += 1
			var center: Vector3 = _find_dense()
			# 跨距淡出序列：近(42m) → 中(200m) → 远(500m) → 消失(1200m)
			var dists: Array = [42.0, 200.0, 500.0, 1200.0]
			if _step <= dists.size():
				_place_around(center, float(dists[_step - 1]), 45.0, -8.0, "0%d_dist%d" % [_step + 1, int(dists[_step - 1])])
			else:
				_phase = 2
				_settle_at = f + 10
		return false
	if _phase == 2:  # 确定性：同 center 重建两次比签名
		if f >= _settle_at:
			var cc: Vector2 = _world.center
			_world._rebuild_decor(cc.x, cc.y)
			var sig1: Array = _grass_sig()
			_world._rebuild_decor(cc.x, cc.y)
			var sig2: Array = _grass_sig()
			var match1: bool = sig1.size() == sig2.size() and sig1.size() > 0
			if match1:
				for k in range(sig1.size()):
					if str(sig1[k]) != str(sig2[k]):
						match1 = false
						break
			var verdict: String = "ok" if match1 else "MISMATCH"
			_lines.append("determinism=%s samples=%d" % [verdict, sig1.size()])
			print("GRASS determinism=", verdict, " samples=", sig1.size())
			var fp: FileAccess = FileAccess.open(BASE + "/grass_data.txt", FileAccess.WRITE)
			if fp != null:
				for ln: String in _lines:
					fp.store_string(ln + "\n")
				fp.close()
			print("GRASS done")
			quit()
			return true
	return false
