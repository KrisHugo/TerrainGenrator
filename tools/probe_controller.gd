extends SceneTree
var _main: Node
var _world
var _player
var _f := 0
var _phase := 0
var _start_pos := Vector3.ZERO
var _min_clear := 1e9
var _pitched := false

func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")

func _settled() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty(): return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null: return false
	return true

func _surface(x: float, z: float) -> float:
	var h: float = _world.ring_height_at(x, z)
	if is_nan(h): h = _world.ground_height(x, z)
	return maxf(h, _world.sea)

func _process(_delta: float) -> bool:
	_f += 1
	if _f > 3000:
		print("TIMEOUT phase=", _phase); quit(1); return true
	if _phase == 0:
		if _settled():
			# 1) 地图上实测 40° 陡坡点测试上坡（world.ground_height 实测 tan≈0.84）
			var best := Vector2(-91300.0, 174700.0)
			print("CTRL slope point=", best)
			_player.set("flying", false)
			_player.set("velocity", Vector3.ZERO)
			_player.global_position = Vector3(best.x, _surface(best.x, best.y) + 0.1, best.y)
			var hc: float = _surface(best.x, best.y)
			var hx2: float = _surface(best.x + 4.0, best.y)
			var hz2: float = _surface(best.x, best.y + 4.0)
			var g := Vector2(hx2 - hc, hz2 - hc)
			var yaw: float = atan2(-g.x, -g.y)  # 面向最陡上坡
			_player.set("_yaw", yaw)
			_world.center = best
			_world.recentre(true)
			_phase = 1; _f = 0
		return false
	if _phase == 1:
		if _f == 60 and _settled():
			_start_pos = _player.global_position
			Input.action_press("move_forward")
			_phase = 2; _f = 0
		return false
	if _phase == 2:
		if _f >= 120:
			Input.action_release("move_forward")
			var pos: Vector3 = _player.global_position
			var moved: float = Vector2(pos.x - _start_pos.x, pos.z - _start_pos.z).length()
			var surf: float = _surface(pos.x, pos.z)
			print("CTRL uphill moved=", round(moved * 10.0) / 10.0, " height_delta=", round((pos.y - _start_pos.y) * 10.0) / 10.0,
					" dy_to_surface=", round((pos.y - surf) * 100.0) / 100.0, " grounded=", _player.get("_grounded"))
			# 2) 飞行防穿地：从地面附近向斜下方持续冲刺
			_player.set("flying", true)
			var p0: Vector3 = _player.global_position
			_player.global_position = Vector3(p0.x, _surface(p0.x, p0.z) + 8.0, p0.z)
			_player.set("_pitch", deg_to_rad(-55.0))
			Input.action_press("move_forward")
			Input.action_press("sprint")
			Input.action_press("jump")  # 上升？改按 C 下降
			Input.action_release("jump")
			_phase = 3; _f = 0; _min_clear = 1e9
		return false
	if _phase == 3:
		var pos2: Vector3 = _player.global_position
		var clear: float = pos2.y - _surface(pos2.x, pos2.z)
		_min_clear = minf(_min_clear, clear)
		if _f >= 120:
			Input.action_release("move_forward")
			Input.action_release("sprint")
			print("CTRL fly min_clear=", round(_min_clear * 100.0) / 100.0, " end_clear=", round((pos2.y - _surface(pos2.x, pos2.z)) * 100.0) / 100.0)
			# 3) 垂直下降 C 键
			_player.set("flying", true)
			var p3: Vector3 = _player.global_position
			_player.global_position = Vector3(p3.x, _surface(p3.x, p3.z) + 60.0, p3.z)
			Input.action_press("move_back")
			Input.action_release("move_forward")
			Input.action_press("sprint")
			_phase = 4; _f = 0; _min_clear = 1e9
		return false
	if _phase == 4:
		# 用 Input.parse_input_event 模拟 C 键按下
		if _f == 1:
			var ev := InputEventKey.new(); ev.keycode = KEY_C; ev.physical_keycode = KEY_C; ev.pressed = true
			Input.parse_input_event(ev)
		var pos3: Vector3 = _player.global_position
		var cl: float = pos3.y - _surface(pos3.x, pos3.z)
		_min_clear = minf(_min_clear, cl)
		if _f >= 90:
			Input.action_release("move_back"); Input.action_release("sprint")
			var ev2 := InputEventKey.new(); ev2.keycode = KEY_C; ev2.physical_keycode = KEY_C; ev2.pressed = false
			Input.parse_input_event(ev2)
			print("CTRL fly descend min_clear=", round(_min_clear * 100.0) / 100.0)
			print("CTRL PROBE DONE")
			quit(0); return true
		return false
	return false
