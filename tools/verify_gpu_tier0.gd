extends SceneTree
## P10（P2）四档近景环带 + 300m 远景大贴片带 + 首屏高度格排序验收。
##
## 验证项：
##  1) 五条环带几何：近景四档格数 [25,104,244,236]、300m 远带 24m 粗格 528 个；
##     实例池 [40000,83200,39040,12744,25344]；初始各档株数逐格等于 CPU 配额汇总
##     （近景 stride 1/2/10/30；远带 n0=round(粗格中心 8m 格 n8×48/1600)）；
##  2) GPU 顶点解析镜像（格内序号 k×stride → 置换表/抖动/落点）抽格逐点等于 CPU quota 点集；
##  3) 全部 609 近景格 + 528 远带粗格就绪（远带独立路径 ready_ratio==1.0），密度预取无待算格，
##     300m 之外返回 -1；网格纹理 n=103 覆盖 408m；
##  4) 实例池缓冲全部恒等矩阵、启动上传一次，移动/换 seed 后零重写；
##  5) 首屏排序：高度网格首轮建在 TerrainWorld 两环就绪之后，hg_fallback==0；
##  6) 42m/s 移动 2.5s + 10m/s 移动 1.2s：脚下与整圈（含远带）始终 100% 就绪、
##     进入新格 0 miss、跨块后网格重建且株数仍与 CPU 逐格一致；
##  7) 改 scatter seed 触发签名重建：网格重算、环带配额恢复、缓冲不变。
## 截图（--shot=path）：冻结草风时间、钉住机位后存图（与 P1 同机位）。
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/verify_gpu_tier0.gd
##   Godot --path . --resolution 1280x720 --script res://tools/verify_gpu_tier0.gd -- --shot=baseline/gpu_tier0/p2_on.png

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/gpu_tier0"
const SPAWN_X: float = -94000.0
const SPAWN_Z: float = 170800.0
const HEADING: float = 0.4014257
const MOVE_SPEED: float = 42.0
const MOVE_SEC: float = 2.5
const SLOW_SPEED: float = 10.0
const SLOW_SEC: float = 1.2
const STEPS: Array[int] = [1, 2, 10, 30]
const TILE: float = 8.0
const FAR_INDEX: int = 4
const FAR_STEP: int = 3
const EXPECT_CELLS: Array[int] = [25, 104, 244, 236, 528]
const EXPECT_POOLS: Array[int] = [40000, 83200, 39040, 12744, 25344]
const EXPECT_GRID_N: int = 103

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _placed: bool = false
var _step: int = 0
var _fails: int = 0
var _lines: Array[String] = []
var _shot_path: String = ""
var _pos: Vector3 = Vector3.ZERO
var _dir: Vector3 = Vector3.ZERO
var _travelled: float = 0.0
var _move_t: float = 0.0
var _last_foot: Vector2i = Vector2i(99999, 99999)
var _foot_frames: int = 0
var _foot_ready_frames: int = 0
var _enter_miss: int = 0
var _ring_samples: int = 0
var _ring_bad: int = 0
var _settle_frames: int = 0
var _init_bufs: Array = []
var _cam0: Vector2i = Vector2i(99999, 99999)
var _gen0: int = 0
var _pin_y: float = 0.0
var _pinned: bool = false
var _seed_old: int = 0
var _seed_gen0: int = 0
var _cells_total: int = 0
var _slow_t: float = 0.0
var _slow_frames: int = 0
var _slow_ready: int = 0
var _slow_ring_samples: int = 0
var _slow_ring_bad: int = 0
var _far_sampled: int = 0
var _far_bad: int = 0


func _pin_pose() -> void:
	_player.set_physics_process(false)
	_player.set_process(false)
	_player.set("velocity", Vector3.ZERO)
	_player.global_position = Vector3(SPAWN_X, _pin_y, SPAWN_Z)
	_player.rotation = Vector3(0.0, HEADING, 0.0)
	_player.set("_yaw", HEADING)
	_player.set("_pitch", -0.10)
	var cam: Camera3D = _player.get_node("Camera3D")
	cam.position = Vector3(0.0, float(_player.get("eye_height")), 0.0)
	cam.rotation = Vector3(-0.10, 0.0, 0.0)


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	for a: String in OS.get_cmdline_user_args():
		if a.begins_with("--shot="):
			_shot_path = a.trim_prefix("--shot=")
	_dir = Vector3(sin(HEADING), 0.0, cos(HEADING))
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)
	_player.set("_pitch", -0.10)
	var hud: Node = _main.get_node_or_null("HUD")
	if hud != null and _shot_path != "":
		(hud as CanvasLayer).visible = false


func _check(ok: bool, name: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + name + " : " + detail)
	print(("PASS " if ok else "FAIL "), name, " : ", detail)
	if not ok:
		_fails += 1


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _cell_of(wx: float, wz: float) -> Vector2i:
	return Vector2i(floori(wx / TILE), floori(wz / TILE))


func _cam_cell() -> Vector2i:
	var p: Vector3 = _scatter.call("_camera_pos")
	return _cell_of(p.x, p.z)


func _settled() -> bool:
	if _scatter == null or not is_instance_valid(_scatter):
		return false
	if not _rings_ready() or bool(_world.get("_decor_busy")):
		return false
	var st: Dictionary = _scatter.stats()
	if bool(st.get("busy", true)) or int(st.get("total", 0)) <= 0:
		return false
	if not bool(st.get("gpu_ready", false)):
		return false
	if int(st.get("gpu_ring_missing", 99)) > 0:
		return false
	if int(st.get("gpu_dense_pending", 99)) > 0:
		return false
	var cam: Vector2i = _cam_cell()
	if Vector2i(st.get("gpu_cam_cell", Vector2i(99999, 99999))) != cam:
		return false
	for ring: Dictionary in _scatter.get("_gpu_rings"):
		if (ring["origin"] as Vector2i) != cam or bool(ring["dirty"]):
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN_X, SPAWN_Z)
	_pin_y = maxf(gy, _world.sea) + 0.05
	_pos = Vector3(SPAWN_X, maxf(gy, _world.sea) + 1.8, SPAWN_Z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)


## 近景四档 CPU 配额汇总（不含远带）。
func _expected_tiers(cam: Vector2i) -> Array:
	var out: Array = [0, 0, 0, 0]
	var ws: int = int(_world.seed)
	var rings: Array = _scatter.get("_gpu_rings")
	for t in range(4):
		var stride: int = STEPS[t]
		var ring: Dictionary = rings[t]
		var s: int = 0
		for o: Vector2i in (ring["cells"] as Array):
			var n0: int = int(_scatter.call("_gpu_dense_compute", cam + o, ws))
			s += (n0 + stride - 1) / stride
		out[t] = s
	return out


## 300m 远景大贴片带 CPU 配额汇总：粗格中心 8m 格密度 n8 → n0=round(n8×48/1600)。
func _expected_far(cam: Vector2i) -> int:
	var ws: int = int(_world.seed)
	var ring: Dictionary = (_scatter.get("_gpu_rings") as Array)[FAR_INDEX]
	var fc: Vector2i = _scatter.call("_far_cell_of_cam", cam)
	var s: int = 0
	for o: Vector2i in (ring["cells"] as Array):
		var key: Vector2i = _scatter.call("_far_density_key", fc + o)
		var n8: int = int(_scatter.call("_gpu_dense_compute", key, ws))
		s += int(_scatter.call("_far_n0_from_n8", n8))
	return s


## 与 grass_wind.gdshader 的 gpu_mode 顶点分支逐式镜像（近景四档）：k → kk=k×stride → 置换/抖动落点。
func _emulate_gpu_points(cell: Vector2i, tier: int, n0: int) -> PackedVector2Array:
	var sc: Node = _scatter
	var stride: int = STEPS[tier]
	var seed_i: int = int(sc.get("seed"))
	var perms: Array = sc.get("_quota_perms")
	var pidx: int = mini(int(TerrainKernel.hash2(cell.x, cell.y, seed_i + 601) * 4.0), 3)
	var perm: PackedInt32Array = perms[pidx]
	var off: int = int(TerrainKernel.hash2(cell.x, cell.y, seed_i + 602) * 1600.0) % 1600
	var seats: int = (1600 + stride - 1) / stride
	var cell_m: float = TILE / 40.0
	var out := PackedVector2Array()
	var ox: float = float(cell.x) * TILE
	var oz: float = float(cell.y) * TILE
	for k in range(seats):
		var kk: int = k * stride
		if kk >= n0:
			break
		var slot: int = perm[(kk + off) % 1600]
		var gx: int = slot % 40
		var gz: int = slot / 40
		var h1: float = TerrainKernel.hash2(cell.x * 1600 + kk, cell.y * 1600 - kk, seed_i + 501)
		var h2: float = TerrainKernel.hash2(cell.x * 1600 + kk + 911,
				cell.y * 1600 - kk - 577, seed_i + 502)
		out.append(Vector2(ox + (float(gx) + 0.15 + h1 * 0.7) * cell_m,
				oz + (float(gz) + 0.15 + h2 * 0.7) * cell_m))
	return out


func _check_quota_matches_cpu(cam: Vector2i, tag: String) -> void:
	var sc: Node = _scatter
	var rings: Array = sc.get("_gpu_rings")
	var ws: int = int(_world.seed)
	var checked_cells: int = 0
	var bad: int = 0
	var max_diff: float = 0.0
	var count_bad: int = 0
	for t in range(4):
		var ring: Dictionary = rings[t]
		var cells: Array = ring["cells"]
		var picks: Array = [0, cells.size() / 2, cells.size() - 1]
		for pi: int in picks:
			var cell: Vector2i = cam + (cells[pi] as Vector2i)
			var n0: int = int(sc.call("_gpu_dense_compute", cell, ws))
			var gpu_pts: PackedVector2Array = _emulate_gpu_points(cell, t, n0)
			var cpu_flat: PackedFloat32Array = sc.call("_runtime_chunk_points_quota", cell, t, {})
			var cpu_n: int = cpu_flat.size() / 2
			if gpu_pts.size() != cpu_n or gpu_pts.size() != (n0 + STEPS[t] - 1) / STEPS[t]:
				count_bad += 1
			var n: int = mini(gpu_pts.size(), cpu_n)
			for i in range(n):
				var dx: float = absf(gpu_pts[i].x - cpu_flat[i * 2])
				var dz: float = absf(gpu_pts[i].y - cpu_flat[i * 2 + 1])
				max_diff = maxf(max_diff, maxf(dx, dz))
				if dx > 1e-3 or dz > 1e-3:
					bad += 1
					break
			checked_cells += 1
	_check(count_bad == 0 and bad == 0, "quota_point_set_matches_cpu_" + tag,
			"%d 格（四档各 3 格）GPU 公式 vs CPU quota 点集：数量错=%d 坐标错=%d 最大差=%.6f m" % [
				checked_cells, count_bad, bad, max_diff])


func _snapshot_buffers() -> Array:
	var out: Array = []
	for ring: Dictionary in _scatter.get("_gpu_rings"):
		var mm: MultiMesh = ring["mm"]
		out.append((mm.buffer as PackedFloat32Array).duplicate())
	return out


func _buffers_identical(a: Array, b: Array) -> bool:
	if a.size() != b.size() or a.is_empty():
		return false
	for t in range(a.size()):
		var x: PackedFloat32Array = a[t]
		var y: PackedFloat32Array = b[t]
		if x.size() != y.size():
			return false
		for i in range(x.size()):
			if x[i] != y[i]:
				return false
	return true


func _freeze_time() -> void:
	for mat: ShaderMaterial in _scatter.get("_mats"):
		mat.set_shader_parameter("time_override", 7.0)


## 该 8m 格是否由远带路径负责（不在近景四档环带内）。
func _is_far_only(cam: Vector2i, cell: Vector2i) -> bool:
	var rel: Vector2i = cell - cam
	var t: int = int(_scatter.call("_tier_for_rel", rel.x, rel.y))
	if t < 0:
		return true
	var rings: Array = _scatter.get("_gpu_rings")
	return not ((rings[t] as Dictionary)["cellset"] as Dictionary).has(rel)


## 整圈就绪检查：近景四档按 cam+o 查；远带按粗格中心 8m 格查（只统计远带路径负责的粗格）。
func _all_ring_ready(cam: Vector2i, count_far: bool = true) -> int:
	var bad: int = 0
	var rings: Array = _scatter.get("_gpu_rings")
	for t in range(4):
		var ring: Dictionary = rings[t]
		for o: Vector2i in (ring["cells"] as Array):
			if float(_scatter.call("ready_ratio", cam + o)) < 0.999:
				bad += 1
	if count_far and rings.size() > FAR_INDEX:
		var far_ring: Dictionary = rings[FAR_INDEX]
		var fc: Vector2i = _scatter.call("_far_cell_of_cam", cam)
		for o: Vector2i in (far_ring["cells"] as Array):
			var center: Vector2i = _scatter.call("_far_density_key", fc + o)
			if _is_far_only(cam, center):
				if float(_scatter.call("ready_ratio", center)) < 0.999:
					bad += 1
	return bad


func _far_checks(cam: Vector2i, tag: String) -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	var rings: Array = sc.get("_gpu_rings")
	var far_ring: Dictionary = rings[FAR_INDEX]
	var fc: Vector2i = sc.call("_far_cell_of_cam", cam)
	var exp_far: int = _expected_far(cam)
	var got: Array = st.get("gpu_ring_instances", [])
	var got_far: int = int(got[FAR_INDEX]) if got.size() > FAR_INDEX else -1
	_check(got_far == exp_far, "far_counts_match_cpu_" + tag,
			"远带株数 GPU=%d CPU=%d（528 粗格×48 席配额汇总）" % [got_far, exp_far])
	_check(int(st.get("far_instances", -1)) == exp_far,
			"far_stats_match_" + tag, "stats.far_instances=%d" % int(st.get("far_instances", -1)))
	_check(bool(st.get("far_enabled", false)) and absf(float(st.get("far_radius", 0.0)) - 300.0) < 0.01
			and absf(float(st.get("far_cell_m", 0.0)) - 24.0) < 0.01
			and int(st.get("far_cells", -1)) == 528 and int(st.get("far_pool", -1)) == 25344
			and int(st.get("far_missing", -1)) == 0
			and Vector2i(st.get("far_origin", Vector2i(99999, 99999))) == cam
			and Vector2i(far_ring.get("cam_key", Vector2i(99999, 99999))) == fc,
			"far_ring_synced_" + tag,
			"远带 528 粗格/池 25344/缺格 0/origin=%s cam_key=%s" % [
				str(st.get("far_origin")), str(far_ring.get("cam_key"))])
	# 远带密度键全部已缓存
	var cache: Dictionary = sc.get("_dens_cache")
	var miss: int = 0
	for o: Vector2i in (far_ring["cells"] as Array):
		if not cache.has(sc.call("_far_density_key", fc + o)):
			miss += 1
	_check(miss == 0, "far_density_cached_" + tag, "远带 528 粗格中心密度键缺失=%d（缓存=%d）" % [
			miss, cache.size()])
	# 远带路径就绪（只挑不在近景环内的粗格中心，确认 ready_ratio 走远带分支返回 1.0）
	var sampled: int = 0
	var bad: int = 0
	for o: Vector2i in (far_ring["cells"] as Array):
		var center: Vector2i = sc.call("_far_density_key", fc + o)
		if _is_far_only(cam, center):
			sampled += 1
			if float(sc.call("ready_ratio", center)) < 0.999:
				bad += 1
	_far_sampled = sampled
	_far_bad = bad
	_check(sampled > 100 and bad == 0, "far_ready_100_" + tag,
			"远带路径抽查 %d 个粗格中心（近景环外），未就绪=%d" % [sampled, bad])


func _process(delta: float) -> bool:
	_frame += 1
	if _frame > 6000:
		_check(false, "timeout", "frame=%d step=%d" % [_frame, _step])
		_finish()
		return true
	if _scatter == null or not is_instance_valid(_scatter):
		var h: Node = _main.get_node_or_null("HighDensityGrass")
		if h != null:
			_scatter = h.get("scatter")
	if _scatter == null:
		return false
	if not _placed:
		_place()
		_placed = true
		return false
	if not _settled():
		_settle_frames = 0
		return false
	_settle_frames += 1

	if _step == 0:
		if _settle_frames < 10:
			return false
		if _shot_path != "":
			_freeze_time()
			if not _pinned:
				_pin_pose()
				_pinned = true
				_settle_frames = 0
				return false
			_step = 10
			_settle_frames = 0
			return false
		_run_initial_checks()
		_step = 1
		return false

	# ---- 截图 ----
	if _step == 10:
		if _settle_frames < 24:
			return false
		RenderingServer.force_draw()
		var img: Image = root.get_texture().get_image()
		if img != null:
			img.save_png(_shot_path)
			print("P2_SHOT ", _shot_path)
			_check(true, "shot_saved", _shot_path)
		else:
			_check(false, "shot_saved", "get_image() null")
		_step = 11
		return false
	if _step == 11:
		_finish()
		return true

	# ---- 移动测试（42m/s）----
	if _step == 1:
		var foot: Vector2i = _cam_cell()
		if foot != _last_foot:
			if _last_foot.x != 99999:
				if float(_scatter.call("ready_ratio", foot)) < 0.999:
					_enter_miss += 1
			_last_foot = foot
		_foot_frames += 1
		if float(_scatter.call("ready_ratio", foot)) >= 0.999:
			_foot_ready_frames += 1
		_ring_samples += 1
		if _ring_samples % 15 == 1:
			_ring_bad += _all_ring_ready(foot)
		_move_t += delta
		_travelled = MOVE_SPEED * minf(_move_t, MOVE_SEC)
		_pos = Vector3(SPAWN_X + _dir.x * _travelled, _pos.y, SPAWN_Z + _dir.z * _travelled)
		var gh: float = _world.ring_height_at(_pos.x, _pos.z)
		if is_nan(gh):
			gh = _world.ground_height(_pos.x, _pos.z)
		_pos.y = maxf(gh, _world.sea) + 1.8
		_player.global_position = _pos
		_world.center = Vector2(_pos.x, _pos.z)
		_world.recentre()
		if _move_t >= MOVE_SEC + 0.6:
			_step = 2
			_settle_frames = 0
		return false

	if _step == 2:
		if not _settled():
			return false
		if _settle_frames < 8:
			return false
		_run_final_checks()
		# 开始 10m/s 慢速移动
		_slow_t = 0.0
		_slow_frames = 0
		_slow_ready = 0
		_slow_ring_samples = 0
		_slow_ring_bad = 0
		_last_foot = Vector2i(99999, 99999)
		_step = 5
		return false

	# ---- 10m/s 慢速移动：脚下就绪 100%，远带仍 100% ----
	if _step == 5:
		var foot2: Vector2i = _cam_cell()
		if foot2 != _last_foot:
			if _last_foot.x != 99999:
				if float(_scatter.call("ready_ratio", foot2)) < 0.999:
					_enter_miss += 1
			_last_foot = foot2
		_slow_frames += 1
		if float(_scatter.call("ready_ratio", foot2)) >= 0.999:
			_slow_ready += 1
		_slow_ring_samples += 1
		if _slow_ring_samples % 10 == 1:
			_slow_ring_bad += _all_ring_ready(foot2)
		_slow_t += delta
		_move_t += delta
		_travelled = MOVE_SPEED * MOVE_SEC + SLOW_SPEED * minf(_slow_t, SLOW_SEC)
		_pos = Vector3(SPAWN_X + _dir.x * _travelled, _pos.y, SPAWN_Z + _dir.z * _travelled)
		var gh2: float = _world.ring_height_at(_pos.x, _pos.z)
		if is_nan(gh2):
			gh2 = _world.ground_height(_pos.x, _pos.z)
		_pos.y = maxf(gh2, _world.sea) + 1.8
		_player.global_position = _pos
		_world.center = Vector2(_pos.x, _pos.z)
		_world.recentre()
		if _slow_t >= SLOW_SEC + 0.3:
			_step = 6
			_settle_frames = 0
		return false

	if _step == 6:
		if not _settled():
			return false
		if _settle_frames < 5:
			return false
		_run_slow_checks()
		_seed_old = int(_scatter.get("seed"))
		_seed_gen0 = int(_scatter.stats().get("generation", 0))
		_scatter.set("seed", _seed_old + 7)
		_step = 3
		_settle_frames = 0
		return false

	# ---- 换 seed 重建 ----
	if _step == 3:
		if _settle_frames < 6:
			return false
		_run_seed_checks()
		_step = 4
		return false
	if _step == 4:
		_finish()
		return true
	return false


func _run_initial_checks() -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	_check(bool(st.get("gpu_ready", false)), "gpu_ready", "高度网格纹理已上传")
	var cam: Vector2i = _cam_cell()
	_cam0 = cam
	_gen0 = int(st.get("generation", 0))
	_check(Vector2i(st.get("gpu_cam_cell", Vector2i.ZERO)) == cam, "cam_cell_synced",
			"uniform 相机格=%s 玩家格=%s" % [str(st.get("gpu_cam_cell")), str(cam)])
	var cells: Array = st.get("gpu_ring_cells", [])
	_check(cells == EXPECT_CELLS, "ring_geometry",
			"四档近景 + 300m 远带格数=%s（合计 1137：近景 609 + 粗格 528）" % str(cells))
	var pools: Array = st.get("gpu_ring_pools", [])
	_check(pools == EXPECT_POOLS, "ring_pools",
			"固定实例池=%s 合计=%d" % [str(pools), int(st.get("gpu_pool", 0))])
	var exp: Array = _expected_tiers(cam)
	var got: Array = st.get("gpu_ring_instances", [])
	var got_near: Array = got.slice(0, 4) if got.size() >= 4 else []
	_check(got_near == exp, "tier_counts_match_cpu",
			"近景四档株数 GPU=%s CPU=%s" % [str(got_near), str(exp)])
	_check(st.get("tiers", []) == st.get("packed", []) and st.get("tiers", []) == got_near,
			"stats_tiers_packed", "tiers/packed 同口径（近景四档）")
	var sum_all: int = 0
	for v: int in got:
		sum_all += int(v)
	var sum_near: int = 0
	for v: int in exp:
		sum_near += int(v)
	_check(int(st.get("total", 0)) == sum_all and int(st.get("gpu_ring_inst", -1)) == sum_all,
			"total_matches", "total=%d ring_inst=%d（五档合计）" % [
				int(st.get("total", 0)), int(st.get("gpu_ring_inst", -1))])
	_check(sum_near > 100000 and got_near == exp and int(st.get("total", 0)) >= sum_near,
			"density_not_lowered",
			"近景四档合计 %d 株（tier0=%d，与 P1 一致未降）+ 远带 %d 株" % [
				sum_near, int(exp[0]), int(got[FAR_INDEX]) if got.size() > FAR_INDEX else -1])
	_check(int(st.get("gpu_ring_missing", -1)) == 0 and int(st.get("far_missing", -1)) == 0,
			"ring_quota_complete", "五档配额表无缺格（gpu_ring_missing=%d far_missing=%d）" % [
				int(st.get("gpu_ring_missing", -1)), int(st.get("far_missing", -1))])
	var dense_cached: int = int(st.get("gpu_dense_cached", 0))
	var dense_pending: int = int(st.get("gpu_dense_pending", -1))
	var dense_needed: int = int(st.get("gpu_dense_needed", -1))
	_check(dense_pending == 0 and dense_cached >= 1000 and dense_cached >= dense_needed,
			"dense_prefetch_complete", "密度缓存=%d 需求=%d 待算=%d（近邻 29×29 + 远带粗格）" % [
				dense_cached, dense_needed, dense_pending])
	var grid_n: int = int(st.get("grid_n", 0))
	_check(grid_n == EXPECT_GRID_N, "grid_covers_far",
			"高度网格 %d×%d（共 %d 点，覆盖 408m ≥ 300m 远带）" % [grid_n, grid_n, grid_n * grid_n])
	_far_checks(cam, "init")
	var total_cells: int = 0
	for ring: Dictionary in sc.get("_gpu_rings"):
		total_cells += (ring["cells"] as Array).size()
	_cells_total = total_cells
	var bad: int = _all_ring_ready(cam, true)
	_check(bad == 0 and total_cells == 609 + 528, "all_ring_ready",
			"近景 609 + 远带 528 共 %d 项全就绪，未就绪=%d（其中远带路径 %d 格）" % [
				total_cells, bad, _far_sampled])
	_check(float(sc.call("ready_ratio", cam + Vector2i(48, 0))) < 0.0, "outside_ring_not_ready",
			"300m 外格（+48,0 约 384m）返回 -1")
	# 首屏高度格排序：网格首轮建在 TerrainWorld 两环高度就绪之后
	var gate_ok: bool = _world.has_method("grass_heights_ready") \
			and bool(_world.call("grass_heights_ready")) \
			and bool(sc.call("_world_heights_ready"))
	var hg_fb: int = int(st.get("hg_fallback", -1))
	_check(gate_ok and hg_fb == 0, "first_screen_heights_gated",
			"高度环就绪后才建首轮网格：gate=%s hg_fallback=%d grid_ms=%d grid_cpu_ms=%d（hg=%d dg=%d）" % [
				str(gate_ok), hg_fb, int(st.get("grid_ms", 0)), int(st.get("grid_cpu_ms", 0)),
				int(st.get("hg_cpu_ms", 0)), int(st.get("dg_cpu_ms", 0))])
	_check_quota_matches_cpu(cam, "init")
	# 实例池恒等缓冲（五档）
	var all_identity: bool = true
	var total_pool: int = 0
	var rings: Array = sc.get("_gpu_rings")
	for t in range(rings.size()):
		var ring: Dictionary = rings[t]
		var mm: MultiMesh = ring["mm"]
		var pool: int = int(ring["pool"])
		total_pool += pool
		if mm.instance_count != pool or mm.visible_instance_count != pool:
			all_identity = false
		var b: PackedFloat32Array = mm.buffer
		if b.size() != pool * 16:
			all_identity = false
			continue
		for i in range(pool):
			var o: int = i * 16
			if b[o] != 1.0 or b[o + 5] != 1.0 or b[o + 10] != 1.0:
				all_identity = false
				break
	_check(all_identity and total_pool == 200328, "pool_identity_buffer",
			"五档 %d 实例矩阵全恒等（近景 174984 + 远带 25344）" % total_pool)
	_init_bufs = _snapshot_buffers()
	var td: Array = sc.get("_build_cells")
	_check(td.size() == 609 + 528, "build_cells_all_rings",
			"_build_cells=%d（近景 609 格 + 远带 528 粗格中心键，无逐格打包概念）" % td.size())
	print("P2_INIT total=%d near=%s far=%d cells=%s pools=%s grid_n=%d dense=%d" % [
			int(st.get("total", 0)), str(got_near),
			int(got[FAR_INDEX]) if got.size() > FAR_INDEX else -1,
			str(cells), str(pools), grid_n, dense_cached])


func _run_final_checks() -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	var cam: Vector2i = _cam_cell()
	var moved_cells: int = maxi(absi(cam.x - _cam0.x), absi(cam.y - _cam0.y))
	_check(moved_cells >= 10, "moved_enough_42ms",
			"42m/s 移动了 %d 格（>1 个 64m 量化块）" % moved_cells)
	var ready_ratio: float = float(_foot_ready_frames) / maxf(float(maxi(_foot_frames, 1)), 1.0)
	_check(_enter_miss == 0, "enter_no_miss", "进入新格未就绪次数=%d" % _enter_miss)
	_check(ready_ratio >= 0.999, "foot_ready_100_42ms",
			"42m/s 移动中脚下就绪率 %.2f%%（%d/%d 帧）" % [
				ready_ratio * 100.0, _foot_ready_frames, _foot_frames])
	_check(_ring_bad == 0, "ring_ready_100_42ms",
			"42m/s 移动中抽查全环（近景+远带）%d 次×%d 格，未就绪累计=%d" % [
				_ring_samples / 15, _cells_total, _ring_bad])
	_check(Vector2i(st.get("gpu_cam_cell", Vector2i.ZERO)) == cam, "cam_cell_synced_after_move",
			"uniform 相机格=%s 玩家格=%s" % [str(st.get("gpu_cam_cell")), str(cam)])
	var exp: Array = _expected_tiers(cam)
	var got: Array = st.get("gpu_ring_instances", [])
	var got_near: Array = got.slice(0, 4) if got.size() >= 4 else []
	_check(got_near == exp, "tier_counts_match_cpu_after_move",
			"移动后近景四档 GPU=%s CPU=%s" % [str(got_near), str(exp)])
	_far_checks(cam, "move")
	_check(int(st.get("generation", 0)) >= _gen0 + 2, "grid_rebuilt_cross_quant",
			"移动后 generation %d→%d（跨量化块重算网格）" % [_gen0, int(st.get("generation", 0))])
	_check(int(st.get("grid_ms", 0)) >= 0 and int(st.get("grid_cpu_ms", 0)) >= 0
			and int(st.get("grid_n", 0)) == EXPECT_GRID_N,
			"grid_stats_ok", "grid_n=%d grid_ms=%d grid_cpu_ms=%d hg=%d dg=%d hg_fallback=%d" % [
				int(st.get("grid_n", 0)), int(st.get("grid_ms", 0)), int(st.get("grid_cpu_ms", 0)),
				int(st.get("hg_cpu_ms", 0)), int(st.get("dg_cpu_ms", 0)),
				int(st.get("hg_fallback", -1))])
	_check_quota_matches_cpu(cam, "move")
	var cur: Array = _snapshot_buffers()
	_check(_buffers_identical(_init_bufs, cur), "buffer_zero_reupload",
			"移动后五档实例池缓冲逐 float 与启动时一致（零重写）")
	print("P2_MOVE cells=%d total=%d near=%s far=%d gen=%d" % [
			moved_cells, int(st.get("total", 0)), str(got_near),
			int(got[FAR_INDEX]) if got.size() > FAR_INDEX else -1,
			int(st.get("generation", 0))])


func _run_slow_checks() -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	var cam: Vector2i = _cam_cell()
	var ratio: float = float(_slow_ready) / maxf(float(maxi(_slow_frames, 1)), 1.0)
	_check(ratio >= 0.999, "foot_ready_100_10ms",
			"10m/s 移动中脚下就绪率 %.2f%%（%d/%d 帧）" % [
				ratio * 100.0, _slow_ready, _slow_frames])
	_check(_slow_ring_bad == 0 and _enter_miss == 0, "ring_ready_100_10ms",
			"10m/s 抽查全环（近景+远带）%d 次未就绪=%d，进入新格 miss=%d" % [
				_slow_ring_samples / 10, _slow_ring_bad, _enter_miss])
	var exp: Array = _expected_tiers(cam)
	var got: Array = st.get("gpu_ring_instances", [])
	var got_near: Array = got.slice(0, 4) if got.size() >= 4 else []
	_check(got_near == exp, "tier_counts_match_cpu_after_slow",
			"10m/s 后近景四档 GPU=%s CPU=%s" % [str(got_near), str(exp)])
	_far_checks(cam, "slow")
	print("P2_SLOW cells=%.1f total=%d far=%d frames=%d" % [
			SLOW_SPEED * SLOW_SEC / TILE, int(st.get("total", 0)),
			int(got[FAR_INDEX]) if got.size() > FAR_INDEX else -1, _slow_frames])


func _run_seed_checks() -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	var cam: Vector2i = _cam_cell()
	_check(int(st.get("generation", 0)) > _seed_gen0, "seed_triggers_rebuild",
			"换 seed 后 generation %d→%d" % [_seed_gen0, int(st.get("generation", 0))])
	_check(bool(st.get("gpu_ready", false)) and int(st.get("gpu_ring_missing", 99)) == 0
			and int(st.get("far_missing", 99)) == 0,
			"seed_rings_ready", "换 seed 后五档环带配额恢复、网格纹理已上传")
	var exp: Array = _expected_tiers(cam)
	var got: Array = st.get("gpu_ring_instances", [])
	var got_near: Array = got.slice(0, 4) if got.size() >= 4 else []
	_check(got_near == exp, "seed_counts_match_cpu",
			"换 seed 后近景四档 GPU=%s CPU=%s" % [str(got_near), str(exp)])
	_far_checks(cam, "seed")
	_check_quota_matches_cpu(cam, "seed")
	var cur: Array = _snapshot_buffers()
	_check(_buffers_identical(_init_bufs, cur), "buffer_unchanged_after_seed",
			"换 seed 后五档实例池缓冲仍一致")
	print("P2_SEED seed=%d total=%d near=%s far=%d gen=%d" % [
			int(sc.get("seed")), int(st.get("total", 0)), str(got_near),
			int(got[FAR_INDEX]) if got.size() > FAR_INDEX else -1,
			int(st.get("generation", 0))])


func _finish() -> void:
	if _shot_path == "":
		var fp: FileAccess = FileAccess.open(OUT + "/p2_rings_report.txt", FileAccess.WRITE)
		if fp != null:
			fp.store_string("P10 P2 300m 远景大贴片带 + 首屏高度格排序验收\n\n")
			for ln: String in _lines:
				fp.store_string(ln + "\n")
			fp.store_string("\n总判定: " + ("通过" if _fails == 0 else "失败") + "\n")
			fp.close()
	print("P2_VERIFY n=%d fail=%d %s" % [_lines.size() - _fails, _fails, str(_lines.size())])
	quit(0 if _fails == 0 else 1)
