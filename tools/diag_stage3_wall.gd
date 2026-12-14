extends SceneTree
## 阶段 3 单侧墙钟：同一起点、同一航向、同一速度，跑固定帧数后统计每次重建的主线程墙钟。
## 用法：
##   Godot --headless --path . --script res://tools/diag_stage3_wall.gd -- --quota=1
##   Godot --headless --path . --script res://tools/diag_stage3_wall.gd -- --quota=0
## 只读：不改工程参数，只切换 GrassScatter.quota_mode 做 A/B。
## point/pack 是 4 worker 求和，仅供分项参考；结论一律用 _last_ms 墙钟。

const OUT_DIR := "E:/GodotProjects/TerrainGenrator/baseline"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const HEADING: float = 0.4014257
const SPEED: float = 42.0
const WARMUP_FRAMES: int = 12
const RUN_MS: int = 45000

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _started: bool = false
var _placed: bool = false
var _done: bool = false
var _pos: Vector3 = Vector3.ZERO
var _quota: bool = true
var _last_gen: int = -1
var _cycles: Array = []
var _run_start_ms: int = 0
var _last_tick_ms: int = 0
var _moving_frames: int = 0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--quota="):
			_quota = a.trim_prefix("--quota=") != "0"
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)
	_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _scatter != null:
		_scatter.set("quota_mode", _quota)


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


func _pct(sorted_ms: Array, q: float) -> int:
	if sorted_ms.is_empty():
		return 0
	var i: int = clampi(int(floor(q * float(sorted_ms.size() - 1))), 0, sorted_ms.size() - 1)
	return int(sorted_ms[i])


func _record() -> void:
	var st: Dictionary = _scatter.stats()
	var pt: int = 0
	var pk: int = 0
	for v: int in (_scatter.get("_worker_point_ms") as Array):
		pt += v
	for v: int in (_scatter.get("_worker_pack_ms") as Array):
		pk += v
	_cycles.append({
		"ms": int(st["build_ms"]), "point": pt, "pack": pk,
		"dep": int(st["dirty"][0]) + int(st["dirty"][1]) + int(st["dirty"][2]) + int(st["dirty"][3]),
		"total": int(st["tiers"][0]) + int(st["tiers"][1]) + int(st["tiers"][2]) + int(st["tiers"][3]),
		"tiers": st["tiers"], "frame": _frame,
		# S0：grid 的 pre/queue/cpu 分解（只有 cpu 是算法成本）
		"gpre": int(st.get("grid_pre_ms", 0)),
		"gq": int(st.get("grid_queue_ms", 0)),
		"gcpu": int(st.get("grid_cpu_ms", 0)),
		"hg": int(st.get("hg_cpu_ms", 0)),
		"dg": int(st.get("dg_cpu_ms", 0)),
		"hgnew": int(st.get("hg_new_pts", 0)),
		"dgnew": int(st.get("dg_new_pts", 0)),
		"hgfall": int(st.get("hg_fallback", 0)),
	})


func _finish() -> void:
	var walls: Array = []
	var pts: Array = []
	var pks: Array = []
	var totals: Array = []
	for c: Dictionary in _cycles:
		walls.append(float(c["ms"]))
		pts.append(float(c["point"]))
		pks.append(float(c["pack"]))
		totals.append(float(c["total"]))
	walls.sort()
	pts.sort()
	pks.sort()
	totals.sort()
	var tag: String = "quota" if _quota else "legacy"
	var n: int = walls.size()
	var p50: int = _pct(walls, 0.5)
	var p95: int = _pct(walls, 0.95)
	var wmax: int = int(walls[n - 1]) if n > 0 else 0
	var wmin: int = int(walls[0]) if n > 0 else 0
	# S0：只统计真正发生了 grid 的周期（跨 64m 块），否则 0 会把中位数拉平。
	var gpre: Array = []
	var gq: Array = []
	var gcpu: Array = []
	var gsum: int = 0
	for c: Dictionary in _cycles:
		if int(c["gcpu"]) <= 0 and int(c["gq"]) <= 0:
			continue
		gpre.append(float(c["gpre"]))
		gq.append(float(c["gq"]))
		gcpu.append(float(c["gcpu"]))
		gsum += 1
	gpre.sort()
	gq.sort()
	gcpu.sort()
	var tier_mid: Array = []
	if not _cycles.is_empty():
		tier_mid = (_cycles[_cycles.size() / 2] as Dictionary)["tiers"]
	print("WALL mode=%s cycles=%d run_s=%.1f wall_p50=%d wall_p95=%d wall_min=%d wall_max=%d point_p50_sum=%d pack_p50_sum=%d total_p50=%d tiers_mid=%s spawn=%s" % [
		tag, n, float(RUN_MS) / 1000.0, p50, p95, wmin, wmax,
		_pct(pts, 0.5), _pct(pks, 0.5), _pct(totals, 0.5), str(tier_mid), str(SPAWN)])
	print("WALLGRID mode=%s events=%d pre_p50=%d queue_p50=%d cpu_p50=%d queue_p95=%d cpu_p95=%d queue_max=%d cpu_max=%d" % [
		tag, gsum, _pct(gpre, 0.5), _pct(gq, 0.5), _pct(gcpu, 0.5),
		_pct(gq, 0.95), _pct(gcpu, 0.95),
		_pct(gq, 1.0), _pct(gcpu, 1.0)])
	# 细分：height / density 各多少，以及新算点数（复用命中多少）。
	var hgl: Array = []
	var dgl: Array = []
	var hn: Array = []
	var dn: Array = []
	var hf: Array = []
	for c: Dictionary in _cycles:
		if int(c["gcpu"]) <= 0:
			continue
		hgl.append(float(c["hg"]))
		dgl.append(float(c["dg"]))
		hn.append(float(c["hgnew"]))
		dn.append(float(c["dgnew"]))
		hf.append(float(c["hgfall"]))
	hgl.sort()
	dgl.sort()
	hn.sort()
	dn.sort()
	hf.sort()
	print("WALLGRID2 mode=%s hg_p50=%d dg_p50=%d hgnew_p50=%d dgnew_p50=%d hgfall_p50=%d hgfall_max=%d" % [
		tag, _pct(hgl, 0.5), _pct(dgl, 0.5), _pct(hn, 0.5), _pct(dn, 0.5),
		_pct(hf, 0.5), _pct(hf, 1.0)])
	for c: Dictionary in _cycles:
		print("WALLCYC mode=%s f=%d ms=%d point=%d pack=%d dep=%d total=%d tiers=%s" % [
			tag, int(c["frame"]), int(c["ms"]), int(c["point"]), int(c["pack"]),
			int(c["dep"]), int(c["total"]), str(c["tiers"])])
	var f: FileAccess = FileAccess.open("%s/stage3_wall_%s.txt" % [OUT_DIR, tag], FileAccess.WRITE)
	if f != null:
		f.store_string("mode=%s cycles=%d wall_p50=%d wall_p95=%d wall_min=%d wall_max=%d point_p50_sum=%d pack_p50_sum=%d total_p50=%d tiers_mid=%s\n" % [
			tag, n, p50, p95, wmin, wmax, _pct(pts, 0.5), _pct(pks, 0.5),
			_pct(totals, 0.5), str(tier_mid)])
		for c: Dictionary in _cycles:
			f.store_string("f=%d ms=%d point=%d pack=%d dep=%d total=%d tiers=%s\n" % [
				int(c["frame"]), int(c["ms"]), int(c["point"]), int(c["pack"]),
				int(c["dep"]), int(c["total"]), str(c["tiers"])])
		f.close()
	print("WALL saved %s/stage3_wall_%s.txt" % [OUT_DIR, tag])
	quit()
	_done = true


func _process(delta: float) -> bool:
	if _done:
		return false
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		if _scatter != null:
			# _initialize 里节点树可能还没就绪，这里补一次性写入并核对。
			_scatter.set("quota_mode", _quota)
			if bool(_scatter.get("quota_mode")) != _quota:
				print("WALL ERROR quota_mode 写入失败")
				quit()
				return true
		return false
	if not _started:
		# 注意：不能用 _frame == 1 —— 首帧 scatter 还没取到会提前 return，
		# 摆位就永远不会发生（曾导致角色从原点起跑、环停在旧出生点的假数据）。
		if not _placed:
			_place()
			_placed = true
			return false
		if _frame < WARMUP_FRAMES or not _rings_ready() or bool(_scatter.get("_busy")) \
				or int(_scatter.get("_total")) <= 0:
			return false
		_started = true
		_run_start_ms = Time.get_ticks_msec()
		_last_tick_ms = _run_start_ms
		_last_gen = int(_scatter.stats().get("generation", -1))
		return false

	var busy: bool = bool(_scatter.get("_busy"))
	var gen: int = int(_scatter.stats().get("generation", -1))
	# 重建完成的那一帧记录；generation 只在 merge 完成时 +1。
	if gen != _last_gen and not busy:
		_record()
		_last_gen = gen

	# headless 的 delta 极小，按真实墙钟推进，保证每次运行都走同样的真实时长与距离。
	var now_ms: int = Time.get_ticks_msec()
	var step_s: float = clampf(float(now_ms - _last_tick_ms) / 1000.0, 0.0, 0.5)
	_last_tick_ms = now_ms
	_moving_frames += 1
	var dir: Vector3 = Vector3(sin(HEADING), 0.0, cos(HEADING))
	_pos.x += dir.x * SPEED * step_s
	_pos.z += dir.z * SPEED * step_s
	var gy: float = _world.ground_height(_pos.x, _pos.z)
	_pos.y = maxf(gy, _world.sea) + 1.8
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre()

	if now_ms - _run_start_ms >= RUN_MS:
		_finish()
		return true
	return false
