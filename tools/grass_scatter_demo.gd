extends SceneTree
## 任务 2 验收： GrassScatter 俯视/平视截图 + 跑动帧时间。
## 截图需窗口模式： Godot --path . --script res://tools/grass_scatter_demo.gd
## 无头验证： 加 --headless（不截图，仅输出 stats）

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_scatter"
const GrassScatter := preload("res://scripts/GrassScatter.gd")

var _scatter
var _cam: Camera3D
var _f: int = 0
var _frames: Array[float] = []
var _base_y: float = 0.0
var _spawn: Vector2 = Vector2(-94000.0, 170800.0)
var _shot_done: bool = false
var _busy_max: float = 0.0
var _shooting: bool = false
var _skip_busy_until: int = 0
var _shot_top: bool = false
var _shot_eye: bool = false
var _pending_shot: String = ""
var _run_start: int = -1


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var s := Node3D.new()
	s.set_script(GrassScatter)
	var di := Image.new()
	di.load("E:/GodotProjects/TerrainGenrator/assets/density_map.png")
	var hi := Image.new()
	hi.load("E:/GodotProjects/TerrainGenrator/assets/height_map.png")
	s.set("terrain_rect", Rect2(-94128.0, 170672.0, 256.0, 256.0))
	s.set("density_map", ImageTexture.create_from_image(di))
	s.set("height_map", ImageTexture.create_from_image(hi))
	root.add_child(s)
	_scatter = s
	var himg: Image = hi
	var h01: float = himg.get_pixel(128, 128).r
	_base_y = 579.772495 + h01 * 87.121582 + 1.8
	_cam = Camera3D.new()
	_cam.fov = 70.0
	_cam.near = 0.1
	_cam.far = 400.0
	root.add_child(_cam)
	_cam.make_current()
	_cam.global_position = Vector3(_spawn.x, _base_y + 24.0, _spawn.y)
	_cam.rotation_degrees = Vector3(-90.0, 0.0, 0.0)  # 正俯视
	var sun := DirectionalLight3D.new()
	sun.light_energy = 1.4
	sun.rotation_degrees = Vector3(-45.0, 30.0, 0.0)
	root.add_child(sun)
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.55, 0.72, 0.86)
	e.ambient_light_color = Color(1, 1, 1)
	e.ambient_light_energy = 0.45
	env.environment = e
	root.add_child(env)
	print("SCATTER demo ready base_y=", _base_y)


func _save(name: String) -> void:
	_shooting = true
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(OUT + "/" + name + ".png")
		print("SCATTER shot ", name)
	else:
		print("SCATTER shot skipped (headless) ", name)
	_shooting = false
	_skip_busy_until = _f + 3


func _process(delta: float) -> bool:
	_f += 1
	if not _shooting and _f > _skip_busy_until:
		_frames.append(delta)
	if delta > 0.05 and _f > 30:
		print("SCATTER SPIKE f=", _f, " dt_ms=", delta * 1000.0, " busy=", str(_scatter.call("stats")["busy"]))
	if bool(_scatter.call("stats")["busy"]) and not _shooting and _f > maxi(30, _skip_busy_until):
		_busy_max = maxf(_busy_max, delta)
	if _f % 120 == 0:
		print("SCATTER f=", _f, " ", str(_scatter.call("stats")))
	var st: Dictionary = _scatter.call("stats")
	var vis: Array = st["tiers"]
	var pck: Array = st["packed"]
	var uploaded: bool = int(vis[0]) == int(pck[0]) and int(vis[1]) == int(pck[1]) and int(vis[2]) == int(pck[2])
	var settled: bool = not bool(st["busy"]) and int(st["total"]) > 100000 and uploaded
	if settled and not _shot_top:
		var pk: PackedFloat32Array = _scatter.get("_tier_buf")[0]
		# 行主序：平移在每株的第 3/7/11 位
		print("SCATTER DBG cam=", str(_cam.global_position), " inst_y=", pk[7], " inst_x=", pk[3], " inst_z=", pk[11])
		_save("01_top")
		_shot_top = true
		# 平视：贴近地面朝前看
		_cam.global_position = Vector3(_spawn.x, _base_y + 0.3, _spawn.y)
		_cam.rotation_degrees = Vector3(-8.0, 0.0, 0.0)  # 平视略低头
	if _pending_shot != "":
		_save(_pending_shot)
		_pending_shot = ""
		_shot_eye = true
		_run_start = _f
	elif _shot_top and settled and not _shot_eye:
		_pending_shot = "02_eye"
	if _run_start > 0 and _f >= _run_start and _f <= _run_start + 150:
		# 跑动：向前 4m/s（12m ≈ 1.5 个 chunk）
		_cam.global_position.x += 4.0 * delta
		_cam.global_position.z += 1.2 * delta
		if (_f - _run_start) % 12 == 0:
			_save("anim_%03d" % ((_f - _run_start) / 12))
	if _run_start > 0 and _f >= _run_start + 150 and not bool(_scatter.call("stats")["busy"]):
		_save("03_running")
		var win: Array[float] = _frames.slice(_run_start, _run_start + 150)
		win.sort()
		var med: float = win[win.size() / 2]
		var p95: float = win[int(float(win.size()) * 0.95)]
		var draws: int = Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
		print("SCATTER PERF median_ms=", med * 1000.0, " p95_ms=", p95 * 1000.0,
			" rebuild_worst_frame_ms=", _busy_max * 1000.0, " draw_calls=", draws)
		var fp: FileAccess = FileAccess.open(OUT + "/scatter_report.txt", FileAccess.WRITE)
		if fp != null:
			fp.store_string("stats=" + str(_scatter.call("stats")) + "\nmedian_ms=%.3f\np95_ms=%.3f\nrebuild_worst_frame_ms=%.3f\ndraw_calls=%d\n" % [med * 1000.0, p95 * 1000.0, _busy_max * 1000.0, draws])
			fp.close()
		quit(0)
		return true
	return false
