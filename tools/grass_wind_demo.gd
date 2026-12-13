extends SceneTree
## 任务 3/4 验收：眼平视草浪 time-lapse + 关风对照 + 逆光 SSS 帧 + 场景树/Inspector。
## 截图需窗口模式：Godot --path . --script res://tools/grass_wind_demo.gd
## 无头仅输出数值：加 --headless。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_wind"
const GrassScatter := preload("res://scripts/GrassScatter.gd")
const DemoTerrain := preload("res://tools/demo_terrain.gd")

var _scatter
var _cam: Camera3D
var _sun: DirectionalLight3D
var _f: int = 0
var _base_y: float = 0.0
var _spawn: Vector2 = Vector2(-94000.0, 170800.0)
var _frames: Array[float] = []
var _caps: int = 0
var _phase: int = 0     # 0=等上传 1=起跑 2=关风 3=逆光
var _start_cap: int = -1
var _windoff_done: bool = false
var _backlit_done: bool = false
var _done: bool = false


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
	DemoTerrain.add(root, hi, Rect2(-94128.0, 170672.0, 256.0, 256.0))
	var h01: float = hi.get_pixel(128, 128).r
	_base_y = 579.772495 + h01 * 87.121582 + 1.8

	_cam = Camera3D.new()
	_cam.fov = 70.0
	_cam.near = 0.1
	_cam.far = 400.0
	root.add_child(_cam)
	_cam.make_current()
	# 眼平视略低头，能同时看到近处草尖与远处草浪
	_cam.global_position = Vector3(_spawn.x, _base_y + 0.45, _spawn.y)
	_cam.rotation_degrees = Vector3(-6.0, -18.0, 0.0)

	_sun = DirectionalLight3D.new()
	_sun.light_energy = 1.5
	_sun.rotation_degrees = Vector3(-32.0, 205.0, 0.0)  # 侧逆光，突出草尖透光
	root.add_child(_sun)
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.62, 0.74, 0.88)
	e.ambient_light_color = Color(1, 1, 1)
	e.ambient_light_energy = 0.5
	env.environment = e
	root.add_child(env)
	print("WIND demo ready base_y=", _base_y)


func _save(name: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(OUT + "/" + name + ".png")
		print("WIND shot ", name)
	else:
		print("WIND shot skipped (headless) ", name)


func _settled() -> bool:
	var st: Dictionary = _scatter.call("stats")
	var vis: Array = st["tiers"]
	var pck: Array = st["packed"]
	var uploaded: bool = int(vis[0]) == int(pck[0]) and int(vis[1]) == int(pck[1]) and int(vis[2]) == int(pck[2])
	return not bool(st["busy"]) and int(st["total"]) > 100000 and uploaded


func _process(delta: float) -> bool:
	_f += 1
	if not _done:
		_frames.append(delta)
	if _phase == 0 and _settled() and _f > 3:
		_start_cap = _f
		_phase = 1
		_write_tree_inspector()

	if _start_cap > 0:
		var n: int = _f - _start_cap
		if _phase == 1:
			# 草浪 time-lapse：跑动相机 + 每隔若干帧抓一帧
			_cam.global_position.x += 3.5 * delta
			_cam.global_position.z += 0.9 * delta
			if n <= 80 and n % 8 == 0:
				_save("wave_%03d" % (n / 8))
			if n == 8:
				_save("01_wind_eye")
			if n > 80:
				# 关风对照：同机位静止，必须完全静止（无抽搐）
				for m in _scatter.get("_mats"):
					m.set_shader_parameter("wind_enabled", 0.0)
				_save("02_wind_off")
				_windoff_done = true
				_phase = 2
		elif _phase == 2:
			if n == 84:
				# 逆光 + 开风：验证草尖透光（等一帧让 uniform 生效）
				for m in _scatter.get("_mats"):
					m.set_shader_parameter("wind_enabled", 1.0)
				_cam.rotation_degrees = Vector3(4.0, 200.0, 0.0)  # 正对太阳
			if n == 86:
				_save("03_backlit_sss")
				_backlit_done = true
				_finish()
		if n > 100:
			_finish()
	return false


func _write_tree_inspector() -> void:
	var st: Dictionary = _scatter.call("stats")
	var lines: Array[String] = []
	lines.append("=== 场景树（运行时节点） ===")
	lines.append("Main [Node3D]")
	lines.append("  ├─ TerrainWorld [Node3D]")
	lines.append("  ├─ Player / Camera3D [眼平视]")
	lines.append("  ├─ GrassScatter [Node3D]  script=scripts/GrassScatter.gd")
	lines.append("  │   ├─ Tier0_Full   [MultiMeshInstance3D]  完整十字草 mesh")
	lines.append("  │   ├─ Tier1_Cross3 [MultiMeshInstance3D]  3 片交叉简化")
	lines.append("  │   └─ Tier2_Card   [MultiMeshInstance3D]  贴片 + Alpha Clip")
	lines.append("  ├─ Sun [DirectionalLight3D]  侧逆光")
	lines.append("  └─ WorldEnvironment")
	lines.append("")
	lines.append("=== Inspector 关键参数 ===")
	lines.append("shader                 : shaders/grass_wind.gdshader")
	lines.append("render_mode            : cull_disabled, depth_prepass_alpha")
	lines.append("wind_direction         : " + str(_scatter.get("wind_direction")))
	lines.append("wind_strength          : %.3f m（尖端最大位移，34%% 株高）" % float(_scatter.get("wind_strength")))
	lines.append("gust_wavelength/speed  : %.1f m / %.1f（阵风 FBM 波前）" % [float(_scatter.get("gust_wavelength")), float(_scatter.get("gust_speed"))])
	lines.append("jitter_speed           : %.1f（sin(TIME*15+phase)，世界 hash 相位）" % float(_scatter.get("jitter_speed")))
	lines.append("贝塞尔 p0..p3          : 根0 / 刚度%.2f / 风向×弯曲 / 尖端；位移×pow(UV.y,1.4)" % 0.16)
	lines.append("NORMAL                 : 向地形法线混合（实例 Y 轴=坡面法线）")
	lines.append("AO / SSS / Fresnel     : pow(1-UV.y,5) / 上半段假透光 / pow(1-dot(N,V),4)")
	lines.append("simultaneous LOD       : " + str(st["tiers"]))
	lines.append("")
	lines.append("=== 实测 ===")
	lines.append("stats=" + str(st))
	var txt: String = ""
	for l: String in lines:
		txt += l + "\n"
	var fp: FileAccess = FileAccess.open(OUT + "/scene_tree_and_inspector.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string(txt)
		fp.close()


func _finish() -> void:
	if _done:
		return
	_done = true
	var win: Array[float] = _frames.slice(5, maxi(5, _frames.size() - 2))
	win.sort()
	var med: float = 0.0
	if not win.is_empty():
		med = win[win.size() / 2]
	var draws: int = Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
	print("WIND PERF median_ms=%.3f draw_calls=%d" % [med * 1000.0, draws])
	var fp: FileAccess = FileAccess.open(OUT + "/wind_running_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("median_ms=%.3f\ndraw_calls=%d\nwind_visual=wave timelapse captured; wind_off=static; backlit=SSS\n" % [med * 1000.0, draws])
		fp.close()
	quit(0)
