extends SceneTree
## 移动时帧率归因（只读，不改生成代码）。
##
## 要回答的问题：玩家动起来为什么掉帧，掉在「每帧都慢」还是「偶尔卡一大下」？
## 归因手段：同一段路跑几次，每次只关一个开关，对比帧时间。
##   --near=0    关掉近景急件通道（near_fastlane=false）
##   --grass=0   把 GrassScatter 的 _process 整个关掉（只剩渲染）
##   --vsync=0   关垂直同步（默认关，避免 60 帧天花板遮住问题）
##   --merge=0   重建收尾的合并不分帧（一次合完，对照用）
##   --prof=0    关掉分段计时（默认开：GrassScatter 里 profile_sections）
##   --nearvis=0 只隐藏近景层的 MultiMesh 节点（逻辑照跑，区分「画」还是「算」的代价）
##
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/diag_fps_move.gd -- --speed=42 --run=10
##   ... -- --speed=42 --run=10 --near=0
##
## 输出（人话口径）：
##   FPS_FRAME  帧时间分布：中位 / p90 / p99 / 最大，以及各档桶的帧占比
##   FPS_SEC    每秒一行：fps、主线程 process 时间、当前重建次数
##   FPS_DONE   总结：平均 fps、慢帧占了多少时间、重建次数、_last_ms

const OUT_DIR := "E:/GodotProjects/TerrainGenrator/baseline/fps"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const HEADING: float = 0.4014257

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _placed: bool = false
var _started: bool = false
var _done: bool = false
var _pos: Vector3 = Vector3.ZERO
var _dir: Vector3 = Vector3.ZERO

var _speed: float = 42.0
var _run_ms: int = 10000
var _near_on: bool = true
var _grass_on: bool = true
var _vsync_on: bool = false
var _tag: String = ""
var _upload_us: int = -1
var _merge_us: int = -1
var _switches_applied: bool = false
var _warm_us: int = -1
var _prof_on: bool = true
var _nearvis_on: bool = true
var _workers: int = -1
var _pf_all: Array = []
var _pf_slow: Array = []
const PF_NAMES := ["near_step", "rebuild_start", "busy", "near_collect", "near_verify", "near_flush", "flush_tiers", "total"]

var _run_start_us: int = 0
var _last_us: int = 0
var _travelled: float = 0.0
var _gen_seen: int = -1
var _rebuilds: int = 0

# 帧时间样本（毫秒）
var _dt: Array = []
# 桶：<20 / 20-33 / 33-66 / 66-150 / >150
var _bucket: Array = [0, 0, 0, 0, 0]
# 主线程 process 时间样本（毫秒）
var _proc: Array = []
# 每秒聚合
var _sec_frames: int = 0
var _sec_ms: int = 0
var _sec_start_us: int = 0
var _sec_proc_sum: float = 0.0
var _sec_rebuilds: int = 0
var _last_gen_ms: int = 0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--speed="):
			_speed = maxf(float(a.trim_prefix("--speed=")), 1.0)
		elif a.begins_with("--run="):
			_run_ms = int(float(a.trim_prefix("--run=")) * 1000.0)
		elif a.begins_with("--near="):
			_near_on = float(a.trim_prefix("--near=")) > 0.5
		elif a.begins_with("--grass="):
			_grass_on = float(a.trim_prefix("--grass=")) > 0.5
		elif a.begins_with("--vsync="):
			_vsync_on = float(a.trim_prefix("--vsync=")) > 0.5
		elif a.begins_with("--upload="):
			_upload_us = int(a.trim_prefix("--upload="))
		elif a.begins_with("--merge="):
			_merge_us = int(a.trim_prefix("--merge="))
		elif a.begins_with("--prof="):
			_prof_on = float(a.trim_prefix("--prof=")) > 0.5
		elif a.begins_with("--nearvis="):
			_nearvis_on = float(a.trim_prefix("--nearvis=")) > 0.5
		elif a.begins_with("--workers="):
			_workers = int(a.trim_prefix("--workers="))
		elif a.begins_with("--tag="):
			_tag = a.trim_prefix("--tag=")
	_dir = Vector3(sin(HEADING), 0.0, cos(HEADING))
	DirAccess.make_dir_recursive_absolute(OUT_DIR)
	if not _vsync_on:
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)
	_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	_apply_switches()


## 开关必须在近景通道跑第一格之前落下去：GrassScatter 是运行时才挂上来的节点，
## _initialize 里还拿不到（实测为 null），所以每次重新抓到节点都补设一次。
func _apply_switches() -> void:
	if _scatter == null or not is_instance_valid(_scatter) or _switches_applied:
		return
	_scatter.set("near_fastlane", _near_on)
	if _upload_us >= 0:
		_scatter.set("flush_budget_us", _upload_us)
	if _merge_us >= 0:
		_scatter.set("merge_budget_us", _merge_us)
	if _prof_on:
		_scatter.set("profile_sections", true)
		if _world != null:
			_world.set("profile_apply", true)
	if _workers >= 1:
		_scatter.set("worker_count", _workers)
	if not _nearvis_on:
		var nn: Node = _scatter.get_node_or_null("Near_Feet")
		if nn != null:
			(nn as Node3D).visible = false
	_switches_applied = true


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


func _cell_of(wx: float, wz: float) -> Vector2i:
	var ts: float = float(_scatter.get("tile_size"))
	return Vector2i(floori(wx / ts), floori(wz / ts))


func _foot_ready() -> bool:
	var cell: Vector2i = _cell_of(_pos.x, _pos.z)
	if _scatter.has_method("ready_ratio"):
		return float(_scatter.call("ready_ratio", cell)) >= 0.999
	# 老版本（近景通道之前）没有 ready_ratio：直接查整轮的 tier0 槽位
	var slots: Dictionary = _scatter.get("_cell_slots")
	if not slots.has(cell):
		return false
	var rec: Dictionary = slots[cell]
	if int(rec["tier"]) != 0:
		return false
	var arr: PackedInt32Array = rec["slots"]
	if arr.is_empty():
		return false
	return true


## Object.get 只收一个参数（老版本没有这些字段，会返回 null）。
func _near_write_now() -> int:
	var v: Variant = _scatter.get("_near_write")
	return int(v) if v != null else 0


func _near_cells_now() -> int:
	var v: Variant = _scatter.get("_near_cells")
	return (v as Dictionary).size() if v != null else 0


func _pct(a: Array, q: float) -> float:
	if a.is_empty():
		return 0.0
	var s: Array = a.duplicate()
	s.sort()
	var i: int = clampi(int(floor(q * float(s.size() - 1))), 0, s.size() - 1)
	return float(s[i])


func _sum(a: Array) -> float:
	var t: float = 0.0
	for v: float in a:
		t += v
	return t


func _process(_delta: float) -> bool:
	if _done:
		return true
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		_apply_switches()
		return false
	if not _started:
		if not _placed:
			_place()
			_placed = true
			return false
		if not _rings_ready() or bool(_scatter.get("_busy")) or int(_scatter.get("_total")) <= 0:
			return false
		# 固定热机 1.5s：不能拿「脚下已就绪」当门槛，因为那正是被测对象
		# （近景关掉时 42m/s 脚下永远等不到整轮的 tier0，会把门槛卡死）。
		if _warm_us < 0:
			_warm_us = Time.get_ticks_usec()
			return false
		if Time.get_ticks_usec() - _warm_us < 1500000:
			return false
		_started = true
		_run_start_us = Time.get_ticks_usec()
		_last_us = _run_start_us
		_sec_start_us = _run_start_us
		_gen_seen = int(_scatter.stats().get("generation", -1))
		for i in range(PF_NAMES.size()):
			_pf_all.append([])
			_pf_slow.append([])
		print("FPS_START nearflag=%s near_write=%d" % [
			str(_scatter.get("near_fastlane")), _near_write_now()])
		if not _grass_on:
			_scatter.set_process(false)
		return false

	var now_us: int = Time.get_ticks_usec()
	var dt_ms: float = float(now_us - _last_us) / 1000.0
	_last_us = now_us
	_dt.append(dt_ms)
	if dt_ms > 45.0:
		var pa2: PackedInt32Array = _scatter.get("_prof_sections") if _prof_on else PackedInt32Array()
		var ps: String = ""
		if pa2.size() >= 8:
			for i in range(8):
				ps += "%s=%.1f " % [PF_NAMES[i], float(pa2[i]) / 1000.0]
		print("FPS_SPIKE t=%.2f dt=%.1f %s" % [float(now_us - _run_start_us) / 1000000.0, dt_ms, ps])
	if dt_ms < 20.0:
		_bucket[0] += 1
	elif dt_ms < 33.0:
		_bucket[1] += 1
	elif dt_ms < 66.0:
		_bucket[2] += 1
	elif dt_ms < 150.0:
		_bucket[3] += 1
	else:
		_bucket[4] += 1
	_proc.append(Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0)
	if _prof_on and not _pf_all.is_empty():
		var pf: Variant = _scatter.get("_prof_sections")
		if pf != null and (pf as PackedInt32Array).size() >= 8:
			var pa: PackedInt32Array = pf
			for i in range(8):
				(_pf_all[i] as Array).append(float(pa[i]) / 1000.0)
				if dt_ms > 33.0:
					(_pf_slow[i] as Array).append(float(pa[i]) / 1000.0)

	# 推进（按真实帧时间，速度才是真的）
	var step_s: float = clampf(dt_ms / 1000.0, 0.0, 0.5)
	_travelled += _speed * step_s
	_pos = Vector3(SPAWN.x + _dir.x * _travelled, _pos.y, SPAWN.z + _dir.z * _travelled)
	# 工具自身每帧也别调解析 ground_height()（一次约 1.1ms，会污染被测帧时）：
	# 优先用 O(1) 网格高度缓存，未覆盖再退回解析。
	var gh: float = _world.ring_height_at(_pos.x, _pos.z)
	if is_nan(gh):
		gh = _world.ground_height(_pos.x, _pos.z)
	_pos.y = maxf(gh, _world.sea) + 1.8
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre()

	var gen: int = int(_scatter.stats().get("generation", -1))
	if gen != _gen_seen:
		_gen_seen = gen
		_rebuilds += 1
		_sec_rebuilds += 1
		_last_gen_ms = int(_scatter.get("_last_ms"))

	# 每秒一行
	_sec_frames += 1
	_sec_proc_sum += Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
	_sec_ms = int((now_us - _sec_start_us) / 1000)
	if _sec_ms >= 1000:
		var sec_fps: float = 1000.0 * float(_sec_frames) / float(_sec_ms)
		print("FPS_SEC t=%.1f fps=%.1f mainproc_avg=%.1fms rebuilds=%d last_ms=%d travelled=%.0f" % [
			float(now_us - _run_start_us) / 1000000.0, sec_fps,
			_sec_proc_sum / maxf(float(_sec_frames), 1.0), _sec_rebuilds, _last_gen_ms, _travelled])
		_sec_frames = 0
		_sec_proc_sum = 0.0
		_sec_rebuilds = 0
		_sec_start_us = now_us

	if now_us - _run_start_us >= _run_ms * 1000:
		_finish()
		return true
	return false


func _finish() -> void:
	_done = true
	var elapsed_s: float = float(_last_us - _run_start_us) / 1000000.0
	var n: int = _dt.size()
	if n == 0:
		print("FPS_DONE no frames")
		return
	var fps_avg: float = float(n) / maxf(elapsed_s, 0.001)
	var total_ms: float = _sum(_dt)
	var slow_ms: float = 0.0
	for i in range(n):
		if float(_dt[i]) > 33.0:
			slow_ms += float(_dt[i])
	var b: Array = _bucket
	var mode: String = "near=%d grass=%d vsync=%d" % [
		int(_near_on), int(_grass_on), int(_vsync_on)]
	var tag: String = _tag if _tag != "" else "s%d_%s" % [int(_speed), mode.replace(" ", "").replace("=", "")]
	print("FPS_FRAMES n=%d elapsed=%.2fs fps_avg=%.1f fps_p50=%.1f fps_p10=%.1f" % [
		n, elapsed_s, fps_avg, 1000.0 / maxf(_pct(_dt, 0.5), 0.01),
		1000.0 / maxf(_pct(_dt, 0.9), 0.01)])
	print("FPS_FRAME mode[%s] ms p50=%.1f p90=%.1f p99=%.1f max=%.1f mean=%.1f | buckets <20:%d 20-33:%d 33-66:%d 66-150:%d >150:%d" % [
		mode, _pct(_dt, 0.5), _pct(_dt, 0.9), _pct(_dt, 0.99), _pct(_dt, 1.0),
		total_ms / float(n), b[0], b[1], b[2], b[3], b[4]])
	print("FPS_SLOW frames>33ms=%d (%.1f%% of frames) time_in_slow=%.0fms (%.0f%% of wall)" % [
		b[2] + b[3] + b[4], 100.0 * float(b[2] + b[3] + b[4]) / float(n),
		slow_ms, 100.0 * slow_ms / maxf(total_ms, 1.0)])
	print("FPS_PROC mainproc p50=%.2f p90=%.2f p99=%.2f max=%.2f mean=%.2f ms (占帧时间 %.0f%%)" % [
		_pct(_proc, 0.5), _pct(_proc, 0.9), _pct(_proc, 0.99), _pct(_proc, 1.0),
		_sum(_proc) / float(n), 100.0 * _sum(_proc) / maxf(total_ms, 1.0)])
	if _prof_on and not _pf_all.is_empty() and (_pf_all[0] as Array).size() > 0:
		var parts: Array = []
		for i in range(PF_NAMES.size()):
			var a: Array = _pf_all[i]
			var sl: Array = _pf_slow[i]
			parts.append("%s max=%.1f p90=%.1f mean=%.1f | slow sum=%.0f n=%d max=%.1f" % [
				PF_NAMES[i], _pct(a, 1.0), _pct(a, 0.9), _sum(a) / float(a.size()),
				_sum(sl), sl.size(), _pct(sl, 1.0)])
		for line: String in parts:
			print("FPS_PROF ", line)
	print("FPS_DONE tag=%s speed=%.0f rebuilds=%d rebuild_every=%.2fs last_ms=%d near_cells=%d near_write=%d" % [
		tag, _speed, _rebuilds, elapsed_s / maxf(float(_rebuilds), 1.0), _last_gen_ms,
		_near_cells_now(), _near_write_now()])
