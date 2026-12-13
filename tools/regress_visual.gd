extends SceneTree
## 风格化视觉回归工具（正式工具）。
## 用法：Godot --path . --script res://tools/regress_visual.gd --resolution 960x540
## 阶段 A：6 固定机位 + 36 帧跨环走查 → baseline/
## 阶段 B：3 LUT × GPU/CPU 矩阵 → baseline/matrix/

const BASE := "E:/GodotProjects/TerrainGenrator/baseline"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
var _main: Node
var _player
var _world
var f: int = 0
var _phase: int = 0        # 0=固定机位序列 1=等待摆位 2=走查 3=矩阵
var _wait_shot: String = ""
var _settle_at: int = 0
var _next_phase: int = 0
var _walk_i: int = 0
const WALK_STEPS: int = 36
var _tasks: Array = []
var _task_i: int = -1


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(BASE)
	DirAccess.make_dir_recursive_absolute(BASE + "/frames")
	DirAccess.make_dir_recursive_absolute(BASE + "/matrix")
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_world = _main.get_node("TerrainWorld")
	_player.set("_yaw", deg_to_rad(41.0))
	_player.set("_pitch", deg_to_rad(-5.0))
	print("REGRESS ready")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _shot(path: String) -> void:
	root.get_viewport().get_texture().get_image().save_png(path)


func _place(pos: Vector3, yaw: float, pitch: float, shot: String, next_phase: int) -> void:
	_player.global_position = pos
	_player.set("_yaw", deg_to_rad(yaw))
	_player.set("_pitch", deg_to_rad(pitch))
	_world.center = Vector2(pos.x, pos.z)
	_world.recentre(true)
	_wait_shot = shot
	_settle_at = f + 20
	_next_phase = next_phase
	_phase = 1


func _find_coast() -> Vector3:
	var sea: float = _world.sea
	for radius in [600.0, 900.0, 1200.0, 1600.0, 2200.0, 3000.0]:
		for k in range(36):
			var a: float = TAU * float(k) / 36.0
			var wx: float = SPAWN.x + cos(a) * radius
			var wz: float = SPAWN.z + sin(a) * radius
			var h: float = _world.ground_height(wx, wz)
			if h > sea + 8.0 and h < sea + 70.0:
				return Vector3(wx, h + 5.0, wz)
	return SPAWN + Vector3(800.0, 5.0, 0.0)


func _start_walk() -> void:
	_walk_i = 0
	var wx: float = SPAWN.x
	var wz: float = SPAWN.z
	_player.global_position = Vector3(wx, maxf(_world.ground_height(wx, wz), _world.sea) + 1.8, wz)
	_world.center = Vector2(wx, wz)
	_world.recentre(true)
	_settle_at = f + 20
	_phase = 2


## 矩阵对比必须冻结所有动画 uniform：P5 草地上万叶片随风变形，
## 若 GPU/CPU 两张图相隔 30 帧采样，差异会被误判成渲染路径不一致。
func _freeze_time() -> void:
	var t: float = 12.34
	for m: ShaderMaterial in [_world._terrain_mat, _world._grass_field_mat,
			_world._water_near_mat, _world._water_far_mat]:
		if m != null:
			m.set_shader_parameter("time", t)
	for r: Dictionary in _world._rings:
		for key: String in ["displace_mat", "cpu_mat"]:
			var m: ShaderMaterial = r.get(key) as ShaderMaterial
			if m != null:
				m.set_shader_parameter("time", t)
	for kind: String in _world._decor_mats:
		for m: ShaderMaterial in [_world._decor_mats[kind] as ShaderMaterial,
				_world._decor_hull_mats[kind] as ShaderMaterial]:
			if m != null:
				m.set_shader_parameter("time", t)
	for field: String in ["_sky_mat", "_outline_mat"]:
		var m: ShaderMaterial = _main.get(field) as ShaderMaterial
		if m != null:
			m.set_shader_parameter("time", t)
	# P9：高密度草海 shader 用内建 TIME + 飓风包络，矩阵对比同样必须冻结。
	var hg: Node = _main.get_node("HighDensityGrass")
	if hg != null and hg.scatter != null and is_instance_valid(hg.scatter):
		for m: ShaderMaterial in (hg.scatter.get("_mats") as Array):
			if m != null:
				m.set_shader_parameter("time_override", t)


## P9：高密度草海改为四层 + 预算式脏槽位上传，网格量化重建后需更多帧才追平；
## 矩阵截图必须等它 settled，否则会把"上传中"误判成 GPU/CPU 渲染差异。
func _grass_settled() -> bool:
	var hg: Node = _main.get_node("HighDensityGrass")
	if hg == null or hg.scatter == null or not is_instance_valid(hg.scatter):
		return true
	var g: Dictionary = hg.call("stats")
	if bool(g.get("busy", false)):
		return false
	var tiers: Array = g.get("tiers", [0, 0, 0, 0])
	var packed: Array = g.get("packed", [0, 0, 0, 0])
	for i in range(mini(tiers.size(), packed.size())):
		if int(tiers[i]) != int(packed[i]):
			return false
	var dirty: Array = g.get("dirty", [0, 0, 0, 0])
	for d: int in dirty:
		if int(d) > 0:
			return false
	return true


func _launch_matrix() -> void:
	_main.set_process(false)  # 冻结 Main 每帧写 time；矩阵阶段只由本工具控时
	for th: String in ["day", "dusk", "night"]:
		_tasks.append({"theme": th, "gpu": true})
		_tasks.append({"theme": th, "gpu": false})
	_task_i = -1
	_next_task()


func _next_task() -> void:
	_task_i += 1
	if _task_i >= _tasks.size():
		print("REGRESS done")
		quit()
		return
	var t: Dictionary = _tasks[_task_i]
	_main.call("_apply_theme", str(t["theme"]))
	_world.use_gpu_displacement = bool(t["gpu"])
	_world.recentre(true)
	_freeze_time()
	_wait_shot = ""
	_settle_at = f + 30
	_phase = 3


func _process(_delta: float) -> bool:
	f += 1
	if _phase == 1:  # 等待摆位就绪
		if f >= _settle_at and _rings_ready():
			if not _wait_shot.is_empty():
				_shot(BASE + "/" + _wait_shot + ".png")
				print("REGRESS shot ", _wait_shot)
			_phase = _next_phase
			if _phase == 2:
				_start_walk()
			elif _phase == 3:
				_launch_matrix()
			elif _phase == 4:  # 岸线夜色 Sobel → 再摆位草丛
				_main.call("_apply_theme", "night")
				_settle_at = f + 8
		return false

	if _phase == 4:  # 夜色岸截图，然后切回 day 摆位草丛
		if f >= _settle_at:
			_shot(BASE + "/05_coast_night_sobel.png")
			print("REGRESS shot 05")
			_main.call("_apply_theme", "day")
			var gx: float = SPAWN.x + 120.0
			var gz: float = SPAWN.z + 20.0
			_place(Vector3(gx, _world.ground_height(gx, gz) + 2.2, gz), 200.0, -14.0, "06_grass_day", 2)
		return false

	if _phase == 2:  # 走查：每步 20m + 等就绪
		if f >= _settle_at and _rings_ready():
			_shot(BASE + "/frames/f%03d.png" % _walk_i)
			_walk_i += 1
			if _walk_i >= WALK_STEPS:
				_launch_matrix()
				return false
			var t: float = float(_walk_i) / float(WALK_STEPS)
			var wx: float = SPAWN.x + 900.0 * t
			var wz: float = SPAWN.z + 320.0 * t
			var h: float = _world.ground_height(wx, wz)
			_player.global_position = Vector3(wx, maxf(h, _world.sea) + 1.8, wz)
			_world.center = Vector2(wx, wz)
			_world.recentre(true)
			_settle_at = f + 12
		return false

	if _phase == 3:  # 矩阵：等就绪截图后推进
		if f >= _settle_at and _rings_ready() and _grass_settled():
			_freeze_time()
			var t: Dictionary = _tasks[_task_i]
			var name: String = str(t["theme"]) + ("_gpu" if bool(t["gpu"]) else "_cpu")
			_shot(BASE + "/matrix/" + name + ".png")
			print("REGRESS matrix ", name)
			_next_task()
		return false

	# _phase == 0：固定机位序列
	if f == 340:
		_shot(BASE + "/01_spawn_day.png"); print("REGRESS shot 01")
		_main.call("_apply_theme", "dusk")
	elif f == 346:
		_shot(BASE + "/02_spawn_dusk.png"); print("REGRESS shot 02")
		_main.call("_apply_theme", "night")
	elif f == 352:
		_shot(BASE + "/03_spawn_night.png"); print("REGRESS shot 03")
		_main.call("_apply_theme", "day")
	elif f == 360:
		_place(_find_coast(), 180.0, -3.0, "04_coast_day", 4)
	return false
