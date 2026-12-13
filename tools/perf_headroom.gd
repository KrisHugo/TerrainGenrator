extends SceneTree
## P7 真实帧率余量采样（正式工具）。
## 解除 vsync 与 Engine.max_fps，采样三场景的墙钟帧时，给出未锁帧余量。
## 用法：Godot --path . --script res://tools/perf_headroom.gd --resolution 1920x1080
## 注意：必须在有显示模式跑（无头下 GPU 位移会落 CPU 路径，且渲染时钟不真实）。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/headroom.txt"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const SAMPLES: int = 180

var _main: Node
var _player
var _world
var f: int = 0
var _scene: int = 0
var _scene_frames: int = 0
var _t_start: int = 0
var _t_prev: int = 0
var _acc_frame: float = 0.0
var _acc_draw: float = 0.0
var _acc_prim: float = 0.0
var _acc_vmem: float = 0.0
var _lines: Array = []
var _samples: Array = []
var _max_frame: float = 0.0
var _min_frame: float = 1e9
var _started: bool = false


func _initialize() -> void:
	# A0 核心：解除所有帧率上限，测未锁帧真实能力。
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	Engine.physics_ticks_per_second = 60
	print("HEADROOM vsync=", DisplayServer.window_get_vsync_mode(), " max_fps=", Engine.max_fps)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_world = _main.get_node("TerrainWorld")
	_player.set("_yaw", deg_to_rad(41.0))
	_player.set("_pitch", deg_to_rad(-5.0))


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _decor_instances() -> int:
	# 按 kind 取最大值去重：queue_free 瞬态新旧并存时每 kind 仍只算一份。
	var counts: Dictionary = {}
	var d: Node = _world.get_node("Decorations")
	if d == null:
		return 0
	for c in d.get_children():
		if c is MultiMeshInstance3D and (c as MultiMeshInstance3D).multimesh != null:
			if not str(c.name).contains("Outline"):
				var n: String = str(c.name)
				# P7 起 MultiMesh 持久复用，instance_count 是预分配容量，
				# 实际绘制量要看 visible_instance_count。
				counts[n] = maxi(int(counts.get(n, 0)), (c as MultiMeshInstance3D).multimesh.visible_instance_count)
	var t: int = 0
	for k: String in counts:
		t += int(counts[k])
	return t


func _field_instances() -> int:
	var d: Node = _world.get_node("GrassField")
	if d == null:
		return 0
	var t: int = 0
	for c in d.get_children():
		if c is MultiMeshInstance3D and (c as MultiMeshInstance3D).multimesh != null:
			t += (c as MultiMeshInstance3D).multimesh.instance_count
	return t


## P7：运行时高密度草海实例数（运行时模式全程可用，K 关闭时为 0）。
func _high_grass_instances() -> int:
	var hg: Node = _main.get_node("HighDensityGrass")
	if hg == null:
		return 0
	var st: Dictionary = hg.call("stats")
	if not bool(st.get("active", false)):
		return 0
	return int(st.get("total", 0))


func _place_scene(s: int) -> void:
	_scene = s
	_scene_frames = -24  # 负计数=摆位后等 24 帧稳定，不采进样本
	_samples.clear()
	_acc_frame = 0.0
	_acc_draw = 0.0
	_acc_prim = 0.0
	_acc_vmem = 0.0
	_max_frame = 0.0
	_min_frame = 1e9
	if s == 0:  # 远视距：高空看远环
		_player.global_position = Vector3(SPAWN.x, _world.ground_height(SPAWN.x, SPAWN.z) + 220.0, SPAWN.z)
		_player.set("_pitch", deg_to_rad(-18.0))
		_main.call("_apply_theme", "day")
	elif s == 1:  # 黄昏 LUT：出生点地平视
		_player.global_position = Vector3(SPAWN.x, maxf(_world.ground_height(SPAWN.x, SPAWN.z), _world.sea) + 1.8, SPAWN.z)
		_player.set("_pitch", deg_to_rad(-5.0))
		_main.call("_apply_theme", "dusk")
	else:  # 水边贴脸
		var sea: float = _world.sea
		var coast: Vector3 = SPAWN + Vector3(800.0, 0.0, 0.0)
		for radius in [600.0, 900.0, 1200.0, 1600.0, 2200.0, 3000.0]:
			var found: bool = false
			for k in range(36):
				var a: float = TAU * float(k) / 36.0
				var wx: float = SPAWN.x + cos(a) * radius
				var wz: float = SPAWN.z + sin(a) * radius
				var h: float = _world.ground_height(wx, wz)
				if h > sea + 8.0 and h < sea + 70.0:
					coast = Vector3(wx, h + 5.0, wz)
					found = true
					break
			if found:
				break
		_player.global_position = coast
		_player.set("_pitch", deg_to_rad(-3.0))
		_main.call("_apply_theme", "day")
	_world.center = Vector2(_player.global_position.x, _player.global_position.z)
	_world.recentre(true)


func _record_scene() -> void:
	var n: int = _samples.size()
	if n < 10:
		return
	var mean_ms: float = _acc_frame / float(n) * 1000.0
	var sorted: Array = _samples.duplicate()
	sorted.sort()
	var p95_ms: float = float(sorted[mini(int(float(n) * 0.95), n - 1)]) * 1000.0
	var names: Array = ["远视距(day)", "黄昏LUT(出生点地平视)", "水边贴脸(day)"]
	var line: String = "%s | 未锁帧 平均 %.2f ms (%.1f fps) | p95 %.2f ms (%.1f fps) | 最快 %.2f ms | 最慢 %.2f ms | draw %.0f | prim %.0f | vmem %.1fMB | decor %d | field %d | 高密度草 %d" % [
		str(names[_scene]), mean_ms, 1000.0 / maxf(mean_ms, 0.01),
		p95_ms, 1000.0 / maxf(p95_ms, 0.01),
		_min_frame * 1000.0, _max_frame * 1000.0,
		_acc_draw / float(n), _acc_prim / float(n), _acc_vmem / float(n) / 1048576.0,
		_decor_instances(), _field_instances(), _high_grass_instances(),
	]
	_lines.append(line)
	print("HEADROOM ", line)


func _process(delta: float) -> bool:
	f += 1
	if f < 340 or not _rings_ready():
		return false
	var now: int = Time.get_ticks_usec()
	if not _started:
		_place_scene(0)
		_started = true
		_t_prev = now
		return false
	var dt: float = float(now - _t_prev) / 1000000.0
	_t_prev = now
	if _scene_frames < 0:
		_scene_frames += 1
		return false
	_acc_frame += dt
	_samples.append(dt)
	_max_frame = maxf(_max_frame, dt)
	_min_frame = minf(_min_frame, dt)
	_acc_draw += float(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	_acc_prim += float(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
	_acc_vmem += float(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED))
	_scene_frames += 1
	if _scene_frames >= SAMPLES:
		_record_scene()
		if _scene >= 2:
			var f2: FileAccess = FileAccess.open(OUT, FileAccess.WRITE)
			if f2 != null:
				f2.store_string("P7 真实帧率余量（vsync 关闭 / Engine.max_fps=0，1920x1080，三场景各 %d 帧；含运行时高密度草海 + 低模树石 + 静态草皮底纹）\n\n" % SAMPLES)
				for ln: String in _lines:
					f2.store_string(ln + "\n")
				f2.store_string("\n对比：上一轮锁帧基线 ~75fps。未锁帧 fps 若显著高于 75，说明旧数据被刷新率锁住，\n")
				f2.store_string("草实例预算按未锁帧 p95 帧时反推：目标 60fps(16.7ms) 时余量 = 16.7 - p95。\n")
				f2.close()
			print("HEADROOM saved ", OUT)
			quit()
			return true
		_place_scene(_scene + 1)
	return false
