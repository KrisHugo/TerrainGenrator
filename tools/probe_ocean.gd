extends SceneTree
const OUT := "E:/GodotProjects/TerrainGenrator/baseline/unify"
var _main: Node
var _world
var _player
var _f := 0
var _state := 0
var _shots := [["ocean_day", "day"], ["ocean_dusk", "dusk"], ["ocean_night", "night"]]
var _idx := 0
var _yaw := 0.0
func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
func _settled() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty(): return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null: return false
	return true
func _find_sea(from: Vector2, dir: Vector2, dist: float) -> Vector2:
	for d in range(100, 800, 50):
		var p: Vector2 = from + dir * float(d)
		if _world.ground_height(p.x, p.y) < _world.sea - 3.0:
			return p
	return from + dir * dist
func _process(_delta: float) -> bool:
	_f += 1
	if _f > 1500:
		print("TIMEOUT"); quit(1); return true
	if _state == 0:
		if _settled() and _f > 60:
			# 从出生点向任意方向找最近海洋点
			var sp := Vector2(-94000.0, 170800.0)
			var sea_dir := Vector2(0, 1)
			for k in range(32):
				var a: float = TAU * float(k) / 32.0
				var d := Vector2(cos(a), sin(a))
				var hit := _find_sea(sp, d, 6000.0)
				if hit.distance_to(sp) < 5500.0:
					sea_dir = d
					break
			var sea_pt := _find_sea(sp, sea_dir, 300.0)
			_player.set("flying", true)
			_player.global_position = Vector3(sea_pt.x, _world.sea + 14.0, sea_pt.y)
			_yaw = atan2(-sea_dir.x, -sea_dir.y)
			_player.set("_yaw", _yaw)
			_player.set("_pitch", deg_to_rad(-7.0))
			_world.center = sea_pt
			_world.recentre()
			print("OCEAN point=", sea_pt, " dir=", sea_dir)
			_state = 1; _f = 0
		return false
	if _state == 1:
		if _f > 30 and _settled():
			_main.call("_apply_theme", _shots[_idx][1])
			_state = 2; _f = 0
		return false
	if _state == 2:
		if _f == 20:
			var img: Image = root.get_viewport().get_texture().get_image()
			img.save_png(OUT + "/" + _shots[_idx][0] + ".png")
			print("SHOT ", _shots[_idx][0])
			_idx += 1
			if _idx >= _shots.size():
				print("OCEAN DONE"); quit(0); return true
			_state = 1; _f = 0
		return false
	return false
