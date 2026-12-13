extends SceneTree
## 任务 6 验收：200×200m 视锥剔除 + 动态 instance_count 帧时统计。
## 对比两种抽稀：mode0=原 LOD（默认）/ mode1=蓝噪声。两种都开视锥剔除。
## 用法：Godot --path . --script res://tools/grass_perf_demo.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_perf"
const GrassScatter := preload("res://scripts/GrassScatter.gd")

var _scatter
var _cam: Camera3D
var _f: int = 0
var _base_y: float = 0.0
var _spawn: Vector2 = Vector2(-94000.0, 170800.0)
var _frames: Array[float] = []
var _start: int = -1
var _rebuilds: int = 0
var _last_busy: bool = false
var _mode: int = 0
var _phase: int = 0    # 0=等首帧 1=暖机 2=统计窗
var _done: bool = false
var _shot: bool = false


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	# 与任务 2 已验证的计时口径一致：不改 vsync / max_fps，用 delta 帧时。
	var cull_on: bool = true
	var s := Node3D.new()
	s.set_script(GrassScatter)
	var di := Image.new()
	di.load("E:/GodotProjects/TerrainGenrator/assets/density_map.png")
	var hi := Image.new()
	hi.load("E:/GodotProjects/TerrainGenrator/assets/height_map.png")
	s.set("terrain_rect", Rect2(-94128.0, 170672.0, 256.0, 256.0))
	s.set("density_map", ImageTexture.create_from_image(di))
	s.set("height_map", ImageTexture.create_from_image(hi))
	# 先解析运行参数（必须早于 set，否则 cull 设置无效）
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--decimate="):
			_mode = int(arg.substr(11))
		elif arg.begins_with("--cull="):
			cull_on = int(arg.substr(7)) == 1
	# 200×200m 覆盖：radius 提到 104m；caps 保持 1M 级（不降密度，仅视锥剔除）
	s.set("radius", 104.0)
	s.set("frustum_cull", cull_on)
	s.set("decimation_mode", _mode)
	root.add_child(s)
	_scatter = s
	var h01: float = hi.get_pixel(128, 128).r
	_base_y = 579.772495 + h01 * 87.121582 + 1.8

	_cam = Camera3D.new()
	_cam.fov = 70.0
	_cam.near = 0.1
	_cam.far = 400.0
	root.add_child(_cam)
	_cam.make_current()
	_cam.global_position = Vector3(_spawn.x, _base_y + 1.5, _spawn.y)
	_cam.rotation_degrees = Vector3(-5.0, 0.0, 0.0)

	var sun := DirectionalLight3D.new()
	sun.light_energy = 1.4
	sun.rotation_degrees = Vector3(-30.0, 200.0, 0.0)
	root.add_child(sun)
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.55, 0.72, 0.86)
	e.ambient_light_color = Color(1, 1, 1)
	e.ambient_light_energy = 0.5
	env.environment = e
	root.add_child(env)
	print("PERF demo ready mode=", _mode, " radius=104 frustum=on")


func _settled() -> bool:
	var st: Dictionary = _scatter.call("stats")
	var vis: Array = st["tiers"]
	var pck: Array = st["packed"]
	var uploaded: bool = int(vis[0]) == int(pck[0]) and int(vis[1]) == int(pck[1]) and int(vis[2]) == int(pck[2])
	return not bool(st["busy"]) and int(st["total"]) > 100000 and uploaded


func _process(delta: float) -> bool:
	_f += 1
	var st: Dictionary = _scatter.call("stats")
	# 统计重建次数
	var busy: bool = bool(st["busy"])
	if busy and not _last_busy:
		_rebuilds += 1
	_last_busy = busy

	if _phase == 0 and _settled() and _f > 3:
		_phase = 1
		_start = _f
		# 抓一张视锥剔除生效后的眼平视图
		var img: Image = root.get_viewport().get_texture().get_image()
		if img != null:
			img.save_png(OUT + "/frustum_m%d_cull%d.png" % [_mode, 1 if bool(st["frustum_on"]) else 0])
			print("PERF shot mode", _mode, "cull", st["frustum_on"])

	if _phase >= 1:
		var n: int = _f - _start
		if n > 30:   # 前 30 帧暖机（上传/着色器编译）
			_phase = 2
			_frames.append(delta)   # 用与任务 2 一致的 delta 帧时口径
			if _frames.size() >= 240:
				_finish()
	return false


func _finish() -> void:
	if _done:
		return
	_done = true
	var dt: Array[float] = []
	for v: float in _frames:
		dt.append(v * 1000.0)
	dt.sort()
	var median: float = dt[dt.size() / 2] if not dt.is_empty() else 0.0
	var p95: float = dt[mini(int(float(dt.size()) * 0.95), dt.size() - 1)] if not dt.is_empty() else 0.0
	var st: Dictionary = _scatter.call("stats")
	var draws: int = Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
	var vis: Array = st["tiers"]
	var total_vis: int = int(vis[0]) + int(vis[1]) + int(vis[2])
	var tag: String = "m%d_cull%d" % [_mode, 1 if bool(st["frustum_on"]) else 0]
	var line: String = "mode=%d decimation=%s frustum=%s | 全场株=%d 视锥内可见=%d | median=%.3fms (%.1ffps) | p95=%.3fms (%.1ffps) | draw=%d | cells=%d culled=%d | rebuilds=%d" % [
		_mode, "蓝噪声" if _mode == 1 else "原LOD[1,2,10]", str(st["frustum_on"]),
		int(st["total"]), total_vis, median, 1000.0 / maxf(median, 0.01), p95, 1000.0 / maxf(p95, 0.01),
		draws, int(st["cells"]), int(st["cells"]) + int(st["frustum_culled"]), _rebuilds]
	print("PERF RESULT ", line)
	var fp: FileAccess = FileAccess.open(OUT + "/perf_%s.txt" % tag, FileAccess.WRITE)
	if fp != null:
		fp.store_string("stats=" + str(st) + "\n" + line + "\n")
		fp.close()
	var fp2: FileAccess = FileAccess.open(OUT + "/perf_%s.csv" % tag, FileAccess.WRITE)
	if fp2 != null:
		for v: float in dt:
			fp2.store_string("%.4f\n" % v)
		fp2.close()
	quit(0)
