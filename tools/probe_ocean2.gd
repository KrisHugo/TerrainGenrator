extends SceneTree
const OUT := "E:/GodotProjects/TerrainGenrator/baseline/unify"
var _main: Node
var _world
var _player
var _f := 0
var _state := 0
var _shots := [["ocean2_day", "day"], ["ocean2_dusk", "dusk"], ["ocean2_night", "night"]]
var _idx := 0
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
func _raw(x: float, z: float) -> float:
	var h: float = _world.ring_height_at(x, z)
	if is_nan(h): h = _world.ground_height(x, z)
	return h
func _process(_delta: float) -> bool:
	_f += 1
	if _f > 1500:
		print("TIMEOUT"); quit(1); return true
	if _state == 0:
		if _settled() and _f > 30:
			var sp := Vector2(-94000.0, 170800.0)
			var best := sp
			var best_h := 1e9
			for i in range(-30, 31):
				for j in range(-30, 31):
					var x: float = sp.x + float(i) * 120.0
					var z: float = sp.y + float(j) * 120.0
					var h: float = _raw(x, z)
					if h < best_h:
						best_h = h
						best = Vector2(x, z)
			# 找海面方向
			var dir := Vector2(1, 0)
			var lowest := 1e9
			for k in range(16):
				var a: float = TAU * float(k) / 16.0
				var d := Vector2(cos(a), sin(a))
				var hh: float = _raw(best.x + d.x * 800.0, best.y + d.y * 800.0)
				if hh < lowest:
					lowest = hh
					dir = d
			_player.set("flying", true)
			_player.global_position = Vector3(best.x, _world.sea + 16.0, best.y)
			_player.set("_yaw", atan2(-dir.x, -dir.y))
			_player.set("_pitch", deg_to_rad(-9.0))
			_world.center = best
			_world.recentre()
			print("OCEAN2 point=", best, " raw_h=", round(best_h), " sea=", _world.sea, " dir=", dir)
			_state = 1; _f = 0
		return false
	if _state == 1:
		if _f > 30 and _settled():
			_main.call("_apply_theme", _shots[_idx][1])
			_state = 2; _f = 0
		return false
	if _state == 2:
		if _f == 24:
			var img: Image = root.get_viewport().get_texture().get_image()
			img.save_png(OUT + "/" + _shots[_idx][0] + ".png")
			print("SHOT ", _shots[_idx][0])
			_idx += 1
			if _idx >= _shots.size():
				print("OCEAN2 DONE"); quit(0); return true
			_state = 1; _f = 0
		return false
	return false
