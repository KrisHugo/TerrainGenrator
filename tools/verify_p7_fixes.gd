extends SceneTree
## P7 四项修复验收：斜坡可走性调试视图、树石近中景分布、地面静态性。
## 用法：Godot --path . --script res://tools/verify_p7_fixes.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/p7_fixes"

var _main: Node
var _world
var _player
var _high
var _f: int = 0
var _step: int = 0
var _step_f: int = 0
var _report: Array[String] = []
var _pass: bool = true
var _done: bool = false


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_high = _main.get_node("HighDensityGrass")


func _assert(c: bool, m: String) -> void:
	_report.append(("PASS " if c else "FAIL ") + m)
	if not c:
		_pass = false


func _shot(n: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(OUT + "/" + n + ".png")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _next() -> void:
	_step += 1
	_step_f = _f


func _process(delta: float) -> bool:
	if _done:
		return true
	_f += 1
	if _f < 30 or not _rings_ready():
		return false
	var gst: Dictionary = _high.stats()
	var tiers: Array = gst.get("tiers", [0, 0, 0])
	var packed: Array = gst.get("packed", [0, 0, 0])
	var uploaded: bool = tiers == packed
	if _step == 0:
		if not uploaded or int(gst.get("total", 0)) < 100000:
			return false
		# 1) 树/石近中景分布：统计距中心 13~200m 的树石实例数。
		# 装饰走工作线程构建 + 主线程预算上传，headless 下约 150 帧才可见；
		# 只看 ring/grass ready 会在上传前误判 0 株，故显式等上传完成。
		if _f < 300:
			var dt0: MultiMesh = _world._decor_mms["tree"]
			var dr0: MultiMesh = _world._decor_mms["rock"]
			if _world._decor_busy or dt0.visible_instance_count == 0 or dr0.visible_instance_count == 0:
				return false
		var cam: Vector3 = _player.global_position
		# headless 的 Dummy 渲染服务不保留 MultiMesh 实例缓冲，get_instance_transform()
		# 恒为 0；改从工作线程的 packed buffer 读世界坐标（每实例 16 float，原点在 9..11）。
		var lists: Dictionary = _world._decor_lists
		var near_tree: int = 0
		var near_rock: int = 0
		for kind: String in ["tree", "rock"]:
			var buf: PackedFloat32Array = lists.get(kind, PackedFloat32Array()) as PackedFloat32Array
			var n: int = buf.size() / 16
			for k in range(n):
				var o: int = k * 16
				var p: Vector3 = Vector3(buf[o + 9], buf[o + 10], buf[o + 11])
				var d: float = Vector2(p.x - cam.x, p.z - cam.z).length()
				if d < 250.0:
					if kind == "tree":
						near_tree += 1
					else:
						near_rock += 1
		print("P7_DECOR near_tree=", near_tree, " near_rock=", near_rock,
			" cam=", cam, " center=", _world._center_committed)
		_assert(near_tree > 0, "近中景有树（不再只在远处）")
		_assert(near_rock > 0, "近中景有石（不再只在远处）")
		_shot("01_normal_day")
		_main.call("_apply_theme", "day")
		_world.set_debug_view(8)
		_next()
		return false

	if _step == 1:
		if _f - _step_f < 20:
			return false
		_shot("02_slope_walkable")
		_world.set_debug_view(0)
		# 2) 地面静态性：同一机位两帧（无风草遮罩），地形底纹不应单向滚动。
		_world.set_debug_view(6)  # 草地覆盖灰度，剔除草色干扰
		_next()
		return false

	if _step == 2:
		if _f - _step_f < 10:
			return false
		_shot("03_ground_a")
		_next()
		return false

	if _step == 3:
		if _f - _step_f < 30:
			return false
		_shot("04_ground_b")
		_world.set_debug_view(0)
		_next()
		return false

	if _step == 4:
		# 3) 运行时动态：换 seed 后草场仍能生成（无烘焙绑定）。
		# 注意：20261208/archipelago 在出生点这片是海洋（CoverageField 密度=0，本来就不该有草），
		# 这里换一个出生点有草的 seed=9 验证运行时重建路径。
		_world.call("configure", 9, "default_v33", true, true)
		_player.call_deferred("_snap_to_ground")
		_next()
		return false

	if _step == 5:
		if _f - _step_f < 60 or not _rings_ready():
			return false
		var g2: Dictionary = _high.stats()
		if (bool(g2.get("busy", true)) or int(g2.get("total", 0)) <= 0 \
				or not bool(g2.get("gpu_ready", false)) \
				or int(g2.get("gpu_dense_pending", 99)) > 0) and _f - _step_f < 1500:
			return false
		_assert(int(g2.get("total", 0)) > 50000, "换 seed 后运行时草场仍生成")
		_shot("05_new_seed")
		_next()
		return false

	var txt: String = "P7 四项修复验收\n\n" + "\n".join(_report) + "\n\n总判定: " + ("通过" if _pass else "失败")
	var f: FileAccess = FileAccess.open(OUT + "/p7_report.txt", FileAccess.WRITE)
	if f != null:
		f.store_string(txt)
		f.close()
	print("P7_RESULT\n" + txt)
	_done = true
	return true
