extends SceneTree
## 统一渲染验收截图：等待所有系统就绪后依次截取关键视角（真实窗口渲染）。
## 用法：Godot --path . --resolution 1280x720 --script res://tools/shot_unify.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/unify"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _state: String = "boot"
var _wait: int = 0
var _shots: Array = []
var _idx: int = 0
var _pending_kind: String = ""
var _target_pos: Vector3 = SPAWN
var _need_settle: bool = false
var _scatter_found: bool = false
var _tree_pos: Vector2 = Vector2.ZERO
var _rock_pos: Vector2 = Vector2.ZERO
var _coast_pos: Vector2 = Vector2.ZERO
var _coast_yaw: float = 20.0
var _setup_done: bool = false
var _debug_shadow_off: bool = false


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")


func _rings_ready() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty():
		return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _get_scatter():
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	return _scatter


func _settled() -> bool:
	if not _rings_ready():
		return false
	if bool(_world._decor_busy):
		return false
	if (_world._decor_lists as Dictionary).is_empty():
		return false
	var sc = _get_scatter()
	if sc == null:
		return false
	var st: Dictionary = sc.stats()
	if bool(st.get("busy", true)) or int(st.get("total", 0)) <= 0:
		return false
	if not bool(st.get("gpu_ready", false)):
		return false
	if int(st.get("gpu_ring_missing", 99)) != 0 or int(st.get("gpu_dense_pending", 99)) != 0:
		return false
	var want_c: Vector2 = _world.snapped_center(Vector2(_player.global_position.x, _player.global_position.z), _world.center_snap)
	if _world._center_committed.distance_to(want_c) > _world.center_snap * 0.75:
		return false
	return true


func _place_player(xz: Vector2, lift: float, yaw_deg: float, pitch_deg: float) -> void:
	_player.set("flying", true)
	var h: float = _world.ring_height_at(xz.x, xz.y)
	if is_nan(h):
		h = _world.ground_height(xz.x, xz.y)
	var y: float = maxf(h, _world.sea) + lift
	_player.global_position = Vector3(xz.x, y, xz.y)
	_player.velocity = Vector3.ZERO
	_player.set("_yaw", deg_to_rad(yaw_deg))
	_player.set("_pitch", deg_to_rad(pitch_deg))
	_world.center = xz
	_world.recentre()
	_need_settle = true


func _find_nearest(kind: String, around: Vector2, dmin: float, dmax: float) -> Vector2:
	var buf: PackedFloat32Array = (_world._decor_lists as Dictionary).get(kind, PackedFloat32Array()) as PackedFloat32Array
	var best := Vector2.ZERO
	var best_d: float = 1e12
	for k in range(buf.size() / 16):
		var o: int = k * 16
		var p := Vector2(buf[o + 9], buf[o + 11])
		var d: float = p.distance_to(around)
		if d >= dmin and d <= dmax and d < best_d:
			best_d = d
			best = p
	return best


func _find_coast(around: Vector2) -> Vector2:
	var sea: float = _world.sea
	for radius in [600.0, 900.0, 1200.0, 1600.0, 2200.0, 3000.0]:
		for k in range(36):
			var a: float = TAU * float(k) / 36.0
			var wx: float = around.x + cos(a) * radius
			var wz: float = around.y + sin(a) * radius
			var h: float = _world.ground_height(wx, wz)
			if h > sea + 8.0 and h < sea + 70.0:
				return Vector2(wx, wz)
	return around


func _setup_shots() -> void:
	var sc = _get_scatter()
	# 找近处树/石/海岸
	var sp := Vector2(SPAWN.x, SPAWN.z)
	_tree_pos = _find_nearest("tree", sp, 45.0, 260.0)
	if _tree_pos == Vector2.ZERO:
		_tree_pos = _find_nearest("tree", sp, 0.0, 700.0)
	_rock_pos = _find_nearest("rock", sp, 45.0, 260.0)
	if _rock_pos == Vector2.ZERO:
		_rock_pos = _find_nearest("rock", sp, 0.0, 700.0)
	_coast_pos = _find_coast(sp)
	# 朝海面方向取景：在海岸点周围找最低的地表/海面方向
	var best_h: float = 1e18
	for k in range(24):
		var a: float = TAU * float(k) / 24.0
		var gx: float = _coast_pos.x + cos(a) * 260.0
		var gz: float = _coast_pos.y + sin(a) * 260.0
		var gh: float = _world.ground_height(gx, gz)
		if gh < best_h:
			best_h = gh
			_coast_yaw = rad_to_deg(atan2(-cos(a), -sin(a)))
	print("UNIFY targets tree=", _tree_pos, " rock=", _rock_pos, " coast=", _coast_pos, " yaw=", _coast_yaw)
	_shots = [
		{"name": "01_spawn_day", "theme": "day", "xz": sp, "lift": 1.8, "yaw": 41.0, "pitch": -5.0},
		{"name": "02_spawn_day_up", "theme": "day", "xz": sp, "lift": 1.8, "yaw": 41.0, "pitch": 24.0},
		{"name": "03_spawn_dusk", "theme": "dusk", "xz": sp, "lift": 1.8, "yaw": 41.0, "pitch": -5.0},
		{"name": "04_spawn_night", "theme": "night", "xz": sp, "lift": 1.8, "yaw": 41.0, "pitch": -5.0},
		{"name": "05_meadow_high_day", "theme": "day", "xz": sp, "lift": 42.0, "yaw": 41.0, "pitch": -32.0},
		{"name": "06_meadow_high_no_cloud", "theme": "day", "xz": sp, "lift": 42.0, "yaw": 41.0, "pitch": -32.0, "cloud_off": true},
		{"name": "06b_aerial_cloud_on", "theme": "day", "xz": sp, "lift": 300.0, "yaw": 41.0, "pitch": -58.0},
		{"name": "06c_aerial_cloud_off", "theme": "day", "xz": sp, "lift": 300.0, "yaw": 41.0, "pitch": -58.0, "cloud_off": true},
		{"name": "07_tree_close_day", "theme": "day", "xz": _tree_pos + Vector2(7.0, 5.0), "lift": 1.8, "yaw": 140.0, "pitch": 2.0, "look_at": _tree_pos},
		{"name": "08_rock_close_day", "theme": "day", "xz": _rock_pos + Vector2(6.0, 4.0), "lift": 1.8, "yaw": 140.0, "pitch": -5.0, "look_at": _rock_pos},
		{"name": "09_coast_day", "theme": "day", "xz": _coast_pos, "lift": 12.0, "yaw": _coast_yaw, "pitch": -2.0},
		{"name": "10_coast_dusk", "theme": "dusk", "xz": _coast_pos, "lift": 12.0, "yaw": _coast_yaw, "pitch": -2.0},
		{"name": "10b_meadow_transition_day", "theme": "day", "xz": sp, "lift": 14.0, "yaw": 41.0, "pitch": -16.0},
	]
	# 风场平静/飓风峰值两帧（冻结草海时间）
	var calm: float = 1.0
	var peak: float = 20.0
	for cyc in range(1, 5):
		var h1: float = fposmod(sin(float(cyc) * 127.1 + 3.7) * 43758.5453, 1.0)
		if h1 >= 0.52:
			var pk: float = 0.28 + 0.44 * fposmod(sin(float(cyc) * 127.1 + 19.0) * 43758.5453, 1.0)
			peak = (float(cyc) + pk) * 54.0
			break
	_shots.append({"name": "11_wind_calm_day", "theme": "day", "xz": sp, "lift": 1.8, "yaw": 41.0, "pitch": -8.0, "wind_t": calm})
	_shots.append({"name": "12_wind_peak_day", "theme": "day", "xz": sp, "lift": 1.8, "yaw": 41.0, "pitch": -8.0, "wind_t": peak})
	_setup_done = true


func _apply_shot(s: Dictionary) -> void:
	_main.call("_apply_theme", str(s["theme"]))
	var xz: Vector2 = s["xz"]
	_place_player(xz, float(s["lift"]), float(s["yaw"]), float(s["pitch"]))
	if s.has("look_at"):
		var p: Vector2 = s["look_at"]
		var dx: float = p.x - xz.x
		var dz: float = p.y - xz.y
		_player.set("_yaw", atan2(-dx, -dz))
		_player.set("_pitch", deg_to_rad(float(s.get("pitch", 0.0))))
	var sc = _get_scatter()
	if sc != null:
		var wt: float = float(s.get("wind_t", 0.0))
		for m: ShaderMaterial in sc.get("_mats"):
			m.set_shader_parameter("time_override", wt)
	# 云影对照开关（直接改所有空间材质）
	var off: bool = bool(s.get("cloud_off", false))
	_set_cloud_strength(0.0 if off else 0.66)


func _set_cloud_strength(v: float) -> void:
	var mats: Array = []
	for r in _world._rings:
		for key in ["displace_mat", "cpu_mat"]:
			var m: ShaderMaterial = r.get(key) as ShaderMaterial
			if m != null:
				mats.append(m)
	for kind in _world._decor_mats:
		mats.append(_world._decor_mats[kind])
		mats.append(_world._decor_hull_mats[kind])
	mats.append(_world._grass_field_mat)
	mats.append(_world._water_near_mat)
	mats.append(_world._water_far_mat)
	var sc = _get_scatter()
	if sc != null:
		mats.append_array(sc.get("_mats"))
	for m: ShaderMaterial in mats:
		if m != null:
			m.set_shader_parameter("cloud_shadow_strength", v)


func _process(_delta: float) -> bool:
	_frame += 1
	if _frame > 9000:
		print("UNIFY TIMEOUT state=", _state)
		quit(1)
		return true
	if _state == "boot":
		if _ring_ok_to_setup() and _settled():
			_setup_shots()
			_state = "apply"
		return false
	if _state == "apply":
		if _idx >= _shots.size():
			print("UNIFY DONE")
			quit(0)
			return true
		_apply_shot(_shots[_idx])
		_wait = 0
		_state = "wait"
		return false
	if _state == "wait":
		if _settled():
			_wait += 1
			if _wait >= 24:
				_capture(_shots[_idx])
				_idx += 1
				_state = "apply"
		return false
	return false


func _ring_ok_to_setup() -> bool:
	return _get_scatter() != null


func _capture(s: Dictionary) -> void:
	var path: String = OUT + "/" + str(s["name"]) + ".png"
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(path)
		print("SHOT ", path)
	else:
		printerr("SHOT NULL ", path)
