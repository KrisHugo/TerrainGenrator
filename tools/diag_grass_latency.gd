extends SceneTree
## 草地上屏延迟诊断（只读，不改动工程参数）。
## 以冲刺速度沿固定航向移动，逐帧跟踪 GrassScatter 的重建周期：
##   跨 8m cell -> 启动 rebuild -> worker/grid 完成 -> 脏槽位上传完 -> 前方 cell 有槽位
## 输出每个周期的墙钟耗时、帧数、玩家在这期间前进的距离，以及前方采样缺草数。
##
## 用法：Godot --path . --script res://tools/diag_grass_latency.gd
## headless 可跑（逻辑延迟与上传预算一致；渲染帧时不代表真实 GPU）。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_latency.txt"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const SPRINT_SPEED: float = 42.0
const HEADING: float = 0.4014257  # 23°
const WARMUP_FRAMES: int = 12
const MAX_FRAMES: int = 900
const TILE: float = 8.0

var _main: Node
var _player
var _world
var _scatter
var _frame: int = 0
var _started: bool = false
var _done: bool = false
var _pos: Vector3 = Vector3.ZERO
var _prev_cell: Vector2i = Vector2i(99999, 99999)
var _pending_cross: Dictionary = {}
var _cycle_active: bool = false
var _cycle: Dictionary = {}
var _cycles: Array = []
var _uploaded_total: int = 0
var _prev_idx: Array = [0, 0, 0, 0]
var _run_start_us: int = 0
var _run_frames: int = 0
var _uploaded_by_tier: Array = [0, 0, 0, 0]


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _settled() -> bool:
	if not _rings_ready():
		return false
	if _scatter == null or not is_instance_valid(_scatter):
		return false
	return int(_scatter.get("_busy")) == 0 and int(_scatter.get("_total")) > 0


func _cell_of(p: Vector2) -> Vector2i:
	return Vector2i(floori(p.x / TILE), floori(p.y / TILE))


func _dirty_remaining() -> int:
	var n: int = 0
	var slots: Array = _scatter.get("_dirty_slots")
	var idx: Array = _scatter.get("_dirty_i")
	for t in range(slots.size()):
		n += maxi(0, (slots[t] as PackedInt32Array).size() - int(idx[t]))
	return n


func _forward_missing() -> int:
	# 必须用相机实际朝向；yaw 推导的方向与 -basis.z 相反，会采样到相机背后。
	var cam: Camera3D = _main.get_viewport().get_camera_3d()
	var fwd3: Vector3 = (-cam.global_transform.basis.z).normalized() if cam != null else Vector3.FORWARD
	var dir: Vector2 = Vector2(fwd3.x, fwd3.z).normalized()
	if dir.length_squared() < 0.01:
		dir = Vector2(0.0, 1.0)
	var side: Vector2 = Vector2(dir.y, -dir.x)
	var slots: Dictionary = _scatter.get("_cell_slots")
	var missing: int = 0
	for ahead: float in [0.0, 8.0, 16.0, 24.0, 32.0]:
		for lat: float in [-8.0, 0.0, 8.0]:
			var p: Vector2 = Vector2(_pos.x, _pos.z) + dir * ahead + side * lat
			if not slots.has(_cell_of(p)):
				missing += 1
	return missing


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_pos = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)
	_prev_cell = _cell_of(Vector2(_pos.x, _pos.z))


func _finish() -> void:
	var lines: Array = []
	lines.append("草地加载延迟诊断：冲刺 %.0fm/s，8m cell，64m 高度/密度格量化" % SPRINT_SPEED)
	lines.append("周期数=%d 其中跨 64m 格=%d" % [
		_cycles.size(),
		_cycles.filter(func(c): return bool(c["grid"])).size()])
	var rebuild_ms: Array = []
	var frames_arr: Array = []
	var dist_arr: Array = []
	var drain_arr: Array = []
	var miss_arr: Array = []
	for c: Dictionary in _cycles:
		rebuild_ms.append(float(c["ms"]))
		frames_arr.append(int(c["frames"]))
		dist_arr.append(float(c["dist"]))
		drain_arr.append(int(c["drain_frames"]))
		miss_arr.append(int(c["missing"]))
		lines.append("周期 grid=%s start=%s ms=%d frames=%d 前进=%.1fm 请求延迟=%d帧 dirty=%d(唯一%d) 上传=%d帧 前方缺草=%d/15 命中=%d/%d" % [
			str(c["grid"]), str(c["cell_start"]), int(c["ms"]), int(c["frames"]),
			float(c["dist"]), int(c["req_lag"]), int(c["dirty"]), int(c["dirty_unique"]),
			int(c["drain_frames"]), int(c["missing"]),
			int(c["hits"]), int(c["hits"]) + int(c["misses"])])
	if rebuild_ms.size() > 0:
		rebuild_ms.sort()
		frames_arr.sort()
		dist_arr.sort()
		drain_arr.sort()
		miss_arr.sort()
		var n: int = rebuild_ms.size()
		lines.append("中位：重建 ms=%.0f 帧=%d 前进=%.1fm 上传帧=%d 前方缺草=%d/15" % [
			float(rebuild_ms[n / 2]), int(frames_arr[n / 2]), float(dist_arr[n / 2]),
			int(drain_arr[n / 2]), int(miss_arr[n / 2])])
		lines.append("最差：重建 ms=%.0f 帧=%d 前进=%.1fm 上传帧=%d 前方缺草=%d/15" % [
			float(rebuild_ms[n - 1]), int(frames_arr[n - 1]), float(dist_arr[n - 1]),
			int(drain_arr[n - 1]), int(miss_arr[n - 1])])
		var secs: float = maxf(float(Time.get_ticks_usec() - _run_start_us) / 1000000.0, 0.001)
		lines.append("上传吞吐：累计 %d 槽位 / %d 帧 / %.2fs = %.0f 槽位/帧, %.0f 槽位/秒" % [
			_uploaded_total, _run_frames, secs,
			float(_uploaded_total) / float(maxi(_run_frames, 1)),
			float(_uploaded_total) / secs])
		var dslots: Array = _scatter.get("_dirty_slots")
		var didx: Array = _scatter.get("_dirty_i")
		var writes: Array = _scatter.get("_tier_write")
		var tier_info: Array = []
		for t in range(dslots.size()):
			tier_info.append("t%d:待传%d/已处理%d/槽位%d" % [
				t, maxi(0, (dslots[t] as PackedInt32Array).size() - int(didx[t])),
				int(_uploaded_by_tier[t]), int(writes[t])])
		lines.append("收尾各档：" + " ".join(tier_info))
		lines.append("判读：前进距离即玩家在'旧草还在、新草没上屏'窗口里跑过的路；>8m 就会看到明显空带。")
	var f: FileAccess = FileAccess.open(OUT, FileAccess.WRITE)
	if f != null:
		for ln in lines:
			f.store_string(ln + "\n")
		f.close()
	for ln in lines:
		print("LAT ", ln)
	print("LAT saved ", OUT)
	quit()
	_done = true


func _process(delta: float) -> bool:
	if _done:
		return false
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if not _started:
		if _frame == 1:
			_place()
		if _frame < WARMUP_FRAMES or not _settled():
			return false
		_started = true
		_run_start_us = Time.get_ticks_usec()
		return false

	# 与 perf_spike 相同的推进方式：每帧写玩家位置 + world.center + recentre。
	var dir: Vector3 = Vector3(sin(HEADING), 0.0, cos(HEADING))
	_pos.x += dir.x * SPRINT_SPEED * delta
	_pos.z += dir.z * SPRINT_SPEED * delta
	var gy: float = _world.ground_height(_pos.x, _pos.z)
	_pos.y = maxf(gy, _world.sea) + 1.8
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre()

	var now: int = Time.get_ticks_usec()
	_run_frames += 1
	var idx_now: Array = _scatter.get("_dirty_i")
	var made: int = 0
	for t in range(idx_now.size()):
		var cur: int = int(idx_now[t])
		var tier_made: int = 0
		if cur < int(_prev_idx[t]):
			tier_made = int(_prev_idx[t])
		else:
			tier_made = cur - int(_prev_idx[t])
		made += tier_made
		_uploaded_by_tier[t] = int(_uploaded_by_tier[t]) + tier_made
		_prev_idx[t] = cur
	_uploaded_total += made
	var cell: Vector2i = _cell_of(Vector2(_pos.x, _pos.z))
	var busy: bool = bool(_scatter.get("_busy"))
	if cell != _prev_cell and not _cycle_active:
		_pending_cross = {"frame": _frame, "pos": _pos}
		_prev_cell = cell

	if busy and not _cycle_active:
		_cycle_active = true
		_cycle = {
			"t_start": now, "frame_start": _frame, "pos_start": _pos,
			"cell_start": cell, "grid": bool(_scatter.get("_grid_dirty")),
			"req_frame": int(_pending_cross.get("frame", _frame)),
		}
		_pending_cross.clear()

	if not busy and _cycle_active:
		_cycle_active = false
		var c: Dictionary = _cycle
		c["ms"] = int(_scatter.get("_last_ms"))
		c["frames"] = _frame - int(c["frame_start"])
		c["dist"] = _pos.distance_to(c["pos_start"])
		c["req_lag"] = int(c["frame_start"]) - int(c["req_frame"])
		c["dirty"] = _dirty_remaining()
		# 统计脏队列里有多少是重复槽位：free + realloc 会对同一槽位重复入队。
		var uniq: Dictionary = {}
		var dslots: Array = _scatter.get("_dirty_slots")
		var didx: Array = _scatter.get("_dirty_i")
		for t in range(dslots.size()):
			var arr: PackedInt32Array = dslots[t]
			for k in range(int(didx[t]), arr.size()):
				uniq["%d:%d" % [t, arr[k]]] = true
		c["dirty_unique"] = uniq.size()
		c["drain_frames"] = -1
		c["missing"] = -1
		c["hits"] = int(_scatter.get("_cache_hits"))
		c["misses"] = int(_scatter.get("_cache_misses"))
		_cycles.append(c)

	# 合并完成后的脏槽位仍要逐帧上传，这段才是真正"新草上屏"的等待。
	for c: Dictionary in _cycles:
		var since_merge: int = _frame - int(c["frame_start"]) - int(c["frames"])
		if int(c["drain_frames"]) < 0 and _dirty_remaining() == 0:
			c["drain_frames"] = since_merge
		# 合并当帧槽位表最完整；延后采样会撞上下一次重建的 free 阶段，误报缺草。
		if int(c["missing"]) < 0 and since_merge >= 0:
			c["missing"] = _forward_missing()

	if _frame > 120 + MAX_FRAMES:
		_finish()
		return true
	return false
