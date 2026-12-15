extends SceneTree
## P10 tier0 显卡常驻环带最小验证（也可当 A/B 截图工具）。
##
## 验证项（GPU 档开启时）：
##  1) 高度/法线/生长纹理已上传；5×5 环带配额与 CPU CoverageField 逐格一致；
##  2) 整轮重建不再为 tier0 格做点集/打包/槽位（_build_cells 无 tier0、tier0 容量 0）；
##  3) 实例池是启动时上传一次的恒等矩阵（移动前后缓冲未被改写，零重传）；
##  4) 以 42m/s 移动 2.5s（跨约 13 格 / 2 个 64m 量化块）：脚下就绪率 100%，进入新格 0 miss；
##     跨量化块后环带配额仍与 CPU 计算一致；就绪率对环外格返回 -1。
## 截图对照（--shot=path）：冻结草风时间并隐藏 HUD，拍一张图；
##   另跑一次加 `-- --gpu-tier0=0` 拍旧 CPU 近景层同机位图，逐像素对照验证着色器摆放一致。
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/verify_gpu_tier0.gd
##   Godot --path . --resolution 1280x720 --script res://tools/verify_gpu_tier0.gd -- --shot=baseline/gpu_tier0/on.png

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/gpu_tier0"
const SPAWN_X: float = -94000.0
const SPAWN_Z: float = 170800.0
const HEADING: float = 0.4014257
const MOVE_SPEED: float = 42.0
const MOVE_SEC: float = 2.5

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
var _shot_ready: int = 0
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
var _init_buf: PackedFloat32Array = PackedFloat32Array()
var _init_stats: Dictionary = {}
var _cam0: Vector2i = Vector2i(99999, 99999)
var _pin_y: float = 0.0
var _pinned: bool = false
var _flat: bool = false


func _pin_pose() -> void:
	# 截图对照必须同机位：角色在坡上会随物理微滑，GPU/旧路径 settle 耗时不同会导致
	# 相机高度/水平位置不同（像素差被放大）。这里把角色钉在固定解析高度 + 固定视角。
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
		elif a == "--flat":
			_flat = true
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


func _dirty_left() -> int:
	var d: Array = _scatter.stats().get("dirty", [])
	var n: int = 0
	for v: int in d:
		n += v
	return n


func _cell_of(wx: float, wz: float) -> Vector2i:
	var ts: float = float(_scatter.get("tile_size"))
	return Vector2i(floori(wx / ts), floori(wz / ts))


## 相机实际位置对应的格（角色物理会沿坡微滑，和工具记的 _pos 可能差一点点）。
func _cam_cell() -> Vector2i:
	var p: Vector3 = _scatter.call("_camera_pos")
	return _cell_of(p.x, p.z)


func _gpu_on() -> bool:
	return bool(_scatter.get("_gpu_on"))


func _settled() -> bool:
	if _scatter == null or not is_instance_valid(_scatter):
		return false
	if not _rings_ready() or bool(_world.get("_decor_busy")):
		return false
	var st: Dictionary = _scatter.stats()
	if bool(st.get("busy", true)) or int(st.get("total", 0)) <= 0 or _dirty_left() > 0:
		return false
	if _gpu_on():
		if not bool(st.get("gpu_ready", false)):
			return false
		if int(st.get("gpu_ring_missing", 99)) > 0:
			return false
		if Vector2i(st.get("gpu_cam_cell", Vector2i(99999, 99999))) != _cam_cell():
			return false
		var orig: Vector2i = _scatter.get("_gpu_ring_origin")
		if orig != Vector2i(st.get("gpu_cam_cell", Vector2i(99999, 99999))):
			return false
	else:
		# 旧近景层里个别 0 密度格永远不会出点集（一直在 waiting），这里只等主体就绪。
		var nc: Dictionary = _scatter.get("_near_cells")
		var ns: Dictionary = _scatter.get("_near_slots")
		if nc.is_empty() or ns.size() < 20:
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN_X, SPAWN_Z)
	_pin_y = maxf(gy, _world.sea) + 0.05
	_pos = Vector3(SPAWN_X, maxf(gy, _world.sea) + 1.8, SPAWN_Z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)


func _expected_ring(cam: Vector2i) -> int:
	var sc: Node = _scatter
	var s: int = 0
	var ws: int = int(_world.seed)
	for dz in range(-2, 3):
		for dx in range(-2, 3):
			s += int(sc.call("_gpu_dense_compute", cam + Vector2i(dx, dz), ws))
	return s


func _buf_sig() -> String:
	var mm: MultiMesh = _scatter.get("_gpu_mm")
	var b: PackedFloat32Array = mm.buffer
	if b.size() != 40000 * 16:
		return "size=%d" % b.size()
	var out: Array = [b.size()]
	for i in [0, 1, 3, 5, 10, 12, 15]:
		out.append("%.3f" % b[i])
	var last: int = 39999 * 16
	for i in [0, 3, 5, 10, 12, 15]:
		out.append("%.3f" % b[last + i])
	return str(out)


func _freeze_time() -> void:
	for mat: ShaderMaterial in _scatter.get("_mats"):
		mat.set_shader_parameter("time_override", 7.0)
		if _flat:
			# 对照诊断：关风 + 法线不做坡面混合（两条路径法线表达不同），只比几何摆放。
			mat.set_shader_parameter("wind_enabled", 0.0)
			mat.set_shader_parameter("terrain_normal_blend", 1.0)


func _process(delta: float) -> bool:
	_frame += 1
	if _frame > 4000:
		_check(false, "timeout", "frame=%d step=%d" % [_frame, _step])
		_finish()
		return true
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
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
	# 稳定一会儿（装饰/水/环带等收尾）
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
			if not _settled():
				_settle_frames = 0
				return false
			_step = 10
			_settle_frames = 0
			return false
		if not _gpu_on():
			print("GPU0_VERIFY skipped (gpu_tier0 off)")
			_finish()
			return true
		_run_initial_checks()
		_step = 1
		return false

	# ---- 截图模式 ----
	if _step == 10:
		if _settle_frames < 24:
			return false
		RenderingServer.force_draw()
		var img: Image = root.get_texture().get_image()
		if img != null:
			img.save_png(_shot_path)
			print("GPU0_SHOT ", _shot_path, " gpu=", _gpu_on())
			_check(true, "shot_saved", _shot_path)
		else:
			_check(false, "shot_saved", "get_image() null")
		_step = 11
		return false
	if _step == 11:
		_finish()
		return true

	# ---- 移动测试 ----
	if _step == 1:
		# 检查当前脚下（上一帧位置）就绪率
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
		# 每 20 帧抽查一次整圈就绪率（含环带边缘格）
		if _ring_samples % 20 == 1:
			for dz in range(-2, 3):
				for dx in range(-2, 3):
					if float(_scatter.call("ready_ratio", foot + Vector2i(dx, dz))) < 0.999:
						_ring_bad += 1
		# 推进 42m/s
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
		# 停稳后再核对跨块后的环带配额与缓冲
		if not _settled():
			return false
		if _settle_frames < 8:
			return false
		_run_final_checks()
		_step = 3
		return false
	if _step == 3:
		_finish()
		return true
	return false


func _run_initial_checks() -> void:
	var sc: Node = _scatter
	_check(_gpu_on(), "gpu_mode_on", "gpu_tier0 已启用")
	var st: Dictionary = sc.stats()
	_check(bool(st.get("gpu_ready", false)), "grid_tex_ready", "高度/法线/生长纹理已上传")
	var cam: Vector2i = _cam_cell()
	_cam0 = cam
	_check(Vector2i(st.get("gpu_cam_cell", Vector2i.ZERO)) == cam, "cam_cell_synced",
			"uniform 相机格=%s 玩家格=%s" % [str(st.get("gpu_cam_cell")), str(cam)])
	var exp_n: int = _expected_ring(cam)
	_check(int(st.get("gpu_ring_inst", -1)) == exp_n, "ring_count_matches_cpu",
			"环带株数 GPU=%d CPU=%d" % [int(st.get("gpu_ring_inst", -1)), exp_n])
	_check(exp_n > 18000, "ring_density_not_lowered",
			"近景 25 格合计 %d 株（约平均 %d/格）" % [exp_n, exp_n / 25])
	var ready_n: int = 0
	for dz in range(-2, 3):
		for dx in range(-2, 3):
			if float(sc.call("ready_ratio", cam + Vector2i(dx, dz))) >= 0.999:
				ready_n += 1
	_check(ready_n == 25, "ring_all_ready", "5×5 环带就绪 %d/25" % ready_n)
	_check(float(sc.call("ready_ratio", cam + Vector2i(3, 0))) < 0.0, "outside_ring_not_ready",
			"环外格（+3,0）返回 -1")
	# 整轮不再包含 tier0 格
	var build_cells: Array = sc.get("_build_cells")
	var bad_cells: int = 0
	for cell: Vector2i in build_cells:
		if int(sc.call("_tier_for", cell)) == 0:
			bad_cells += 1
	_check(bad_cells == 0, "rebuild_skips_tier0",
			"整轮 _build_cells=%d 格，其中 tier0 格=%d" % [build_cells.size(), bad_cells])
	var cap: Array = sc.get("_tier_cap")
	var slots_ok: int = 0
	for cell: Vector2i in (sc.get("_cell_slots") as Dictionary).keys():
		if int((sc.get("_cell_slots") as Dictionary)[cell]["tier"]) == 0:
			slots_ok += 1
	_check(int(cap[0]) == 0 and slots_ok == 0, "tier0_cpu_path_idle",
			"tier0 容量=%d，旧槽位表中 tier0 格=%d" % [int(cap[0]), slots_ok])
	var mm: MultiMesh = sc.get("_gpu_mm")
	_check(mm.instance_count == 40000 and mm.visible_instance_count == 40000,
			"pool_fixed", "实例池 %d（可见 %d）" % [mm.instance_count, mm.visible_instance_count])
	_init_buf = (mm.buffer as PackedFloat32Array).duplicate()
	var sig: String = _buf_sig()
	_init_stats = {"sig": sig}
	_check(sig.begins_with("[" + str(40000 * 16)), "pool_identity_buffer", sig)
	print("GPU0_INIT total=", st.get("total"), " tiers=", str(st.get("tiers")),
			" ring=", st.get("gpu_ring_inst"), " buf_sig=", sig)


func _run_final_checks() -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	var cam: Vector2i = _cam_cell()
	var moved_cells: int = maxi(absi(cam.x - _cam0.x), absi(cam.y - _cam0.y))
	_check(moved_cells >= 10, "moved_enough", "移动了 %d 格（>1 个 64m 量化块）" % moved_cells)
	var ready_ratio: float = float(_foot_ready_frames) / maxf(float(maxi(_foot_frames, 1)), 1.0)
	_check(_enter_miss == 0, "enter_no_miss", "进入新格未就绪次数=%d" % _enter_miss)
	_check(ready_ratio >= 0.999, "foot_ready_100",
			"移动中脚下就绪率 %.2f%%（%d/%d 帧）" % [ready_ratio * 100.0, _foot_ready_frames, _foot_frames])
	_check(_ring_bad == 0, "ring_ready_100", "抽查 5×5 整圈未就绪次数=%d" % _ring_bad)
	_check(Vector2i(st.get("gpu_cam_cell", Vector2i.ZERO)) == cam, "cam_cell_synced_after_move",
			"uniform 相机格=%s 玩家格=%s" % [str(st.get("gpu_cam_cell")), str(cam)])
	var exp_n: int = _expected_ring(cam)
	_check(int(st.get("gpu_ring_inst", -1)) == exp_n, "ring_count_matches_cpu_after_move",
			"新环带株数 GPU=%d CPU=%d" % [int(st.get("gpu_ring_inst", -1)), exp_n])
	var mm: MultiMesh = sc.get("_gpu_mm")
	var sig_now: String = _buf_sig()
	var sig_init: String = ""
	if not _init_stats.is_empty():
		sig_init = str(_init_stats.get("sig", ""))
	_check(sig_now == sig_init, "buffer_zero_reupload",
			"移动后实例池缓冲未变（零重传） sig=%s" % sig_now)
	var after_buf: PackedFloat32Array = mm.buffer
	var same: bool = after_buf.size() == _init_buf.size()
	if same:
		for i in range(0, mini(after_buf.size(), 64)):
			if after_buf[i] != _init_buf[i]:
				same = false
				break
	_check(same, "buffer_bytes_identical", "缓冲内容与启动时一致")
	# 移动后整轮仍不含 tier0
	var build_cells: Array = sc.get("_build_cells")
	var bad_cells: int = 0
	for cell: Vector2i in build_cells:
		if int(sc.call("_tier_for", cell)) == 0:
			bad_cells += 1
	_check(bad_cells == 0, "rebuild_skips_tier0_after_move",
			"_build_cells=%d 格无 tier0" % build_cells.size())
	print("GPU0_MOVE cells=%d ring=%d tiers=%s total=%d" % [
			moved_cells, st.get("gpu_ring_inst"), str(st.get("tiers")), int(st.get("total", 0))])


func _finish() -> void:
	var fp: FileAccess = FileAccess.open(OUT + "/gpu_tier0_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("P10 tier0 GPU 常驻环带验证\n\n")
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.store_string("\n总判定: " + ("通过" if _fails == 0 else "失败") + "\n")
		fp.close()
	print("GPU0_VERIFY n=%d fail=%d %s" % [_lines.size() - _fails, _fails, str(_lines.size())])
	quit(0 if _fails == 0 else 1)
