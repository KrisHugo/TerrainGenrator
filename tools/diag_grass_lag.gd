extends SceneTree
## P10（P2）GPU 常驻环带移动诊断（只读）：
## 以 42m/s 沿固定航向移动若干秒，逐帧检查：
##   - 脚下格 ready_ratio 是否 1.0、进入新格有没有未就绪；
##   - 五条环带（近景 609 格 + 300m 远带 528 粗格）是否始终全就绪（抽查）；
##   - 密度预取待算峰值、跨 64m 量化块网格重建次数与耗时、帧时间分布。
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/diag_grass_lag.gd -- --run=6 --speed=42

const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const HEADING: float = 0.4014257
const TILE: float = 8.0

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _placed: bool = false
var _started: bool = false
var _done: bool = false
var _run_ms: int = 6000
var _speed: float = 42.0
var _dir: Vector3 = Vector3.ZERO
var _pos: Vector3 = Vector3.ZERO
var _t0_us: int = 0
var _last_us: int = 0
var _travelled: float = 0.0
var _last_foot: Vector2i = Vector2i(99999, 99999)
var _enter: int = 0
var _enter_miss: int = 0
var _foot_frames: int = 0
var _foot_ready: int = 0
var _ring_bad: int = 0
var _ring_samples: int = 0
var _pending_max: int = 0
var _gen0: int = -1
var _gen: int = 0
var _rebuilds: int = 0
var _grid_ms_max: int = 0
var _dt: Array = []


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--run="):
			_run_ms = int(clampf(float(a.trim_prefix("--run=")), 1.0, 60.0) * 1000.0)
		elif a.begins_with("--speed="):
			_speed = maxf(float(a.trim_prefix("--speed=")), 1.0)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	_dir = Vector3(sin(HEADING), 0.0, cos(HEADING))
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_pos = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)


func _foot_cell() -> Vector2i:
	var p: Vector3 = _scatter.call("_camera_pos")
	return Vector2i(floori(p.x / TILE), floori(p.z / TILE))


func _all_ring_bad(cam: Vector2i) -> int:
	var bad: int = 0
	var rings: Array = _scatter.get("_gpu_rings")
	for t in range(mini(4, rings.size())):
		var ring: Dictionary = rings[t]
		for o: Vector2i in (ring["cells"] as Array):
			if float(_scatter.call("ready_ratio", cam + o)) < 0.999:
				bad += 1
	if rings.size() > 4:
		var far_ring: Dictionary = rings[4]
		var fc: Vector2i = _scatter.call("_far_cell_of_cam", cam)
		for o: Vector2i in (far_ring["cells"] as Array):
			var center: Vector2i = _scatter.call("_far_density_key", fc + o)
			if float(_scatter.call("ready_ratio", center)) < 0.999:
				bad += 1
	return bad


func _pct(a: Array, q: float) -> float:
	if a.is_empty():
		return 0.0
	var s: Array = a.duplicate()
	s.sort()
	return float(s[clampi(int(floor(q * float(s.size() - 1))), 0, s.size() - 1)])


func _process(_delta: float) -> bool:
	if _done:
		return true
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		return false
	if not _placed:
		_place()
		_placed = true
		return false
	if not _started:
		var st0: Dictionary = _scatter.stats()
		if not _rings_ready() or bool(st0.get("busy", true)) or int(st0.get("total", 0)) <= 0 \
				or not bool(st0.get("gpu_ready", false)) \
				or int(st0.get("gpu_ring_missing", 99)) > 0 \
				or int(st0.get("far_missing", 99)) > 0 \
				or int(st0.get("gpu_dense_pending", 99)) > 0:
			return false
		_started = true
		_t0_us = Time.get_ticks_usec()
		_last_us = _t0_us
		_gen0 = int(st0.get("generation", 0))
		_gen = _gen0
		return false
	var now: int = Time.get_ticks_usec()
	var prev_us: int = _last_us
	_dt.append(float(now - prev_us) / 1000.0)
	_last_us = now
	var st: Dictionary = _scatter.stats()
	_pending_max = maxi(_pending_max, int(st.get("gpu_dense_pending", 0)))
	var g: int = int(st.get("generation", 0))
	if g != _gen:
		_gen = g
		if g > _gen0:
			_rebuilds += 1
			_grid_ms_max = maxi(_grid_ms_max, int(st.get("grid_ms", 0)))
	var foot: Vector2i = _foot_cell()
	if foot != _last_foot:
		if _last_foot.x != 99999:
			_enter += 1
			if float(_scatter.call("ready_ratio", foot)) < 0.999:
				_enter_miss += 1
		_last_foot = foot
	_foot_frames += 1
	if float(_scatter.call("ready_ratio", foot)) >= 0.999:
		_foot_ready += 1
	_ring_samples += 1
	if _ring_samples % 20 == 1:
		_ring_bad += _all_ring_bad(foot)
	# 按真实帧时间推进
	var step_s: float = clampf(float(now - prev_us) / 1000000.0, 0.0, 0.05)
	_travelled += _speed * step_s
	_pos = Vector3(SPAWN.x + _dir.x * _travelled, _pos.y, SPAWN.z + _dir.z * _travelled)
	var gh: float = _world.ring_height_at(_pos.x, _pos.z)
	if is_nan(gh):
		gh = _world.ground_height(_pos.x, _pos.z)
	_pos.y = maxf(gh, _world.sea) + 1.8
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre()
	if now - _t0_us >= _run_ms * 1000:
		_done = true
		var fps: float = float(_foot_frames) / (float(now - _t0_us) / 1000000.0)
		print("GRASS_LAG speed=%.0f frames=%d fps=%.1f travelled=%.0fm foot_ready=%.1f%% enter=%d enter_miss=%d ring_bad=%d/%d pending_max=%d rebuilds=%d grid_ms_max=%d dt_p50=%.1f dt_p95=%.1f dt_max=%.1f" % [
			_speed, _foot_frames, fps, _travelled,
			100.0 * float(_foot_ready) / maxf(float(_foot_frames), 1.0),
			_enter, _enter_miss, _ring_bad, _ring_samples * 1137, _pending_max,
			_rebuilds, _grid_ms_max, _pct(_dt, 0.5), _pct(_dt, 0.95), _pct(_dt, 1.0)])
		quit(0)
		return true
	return false
