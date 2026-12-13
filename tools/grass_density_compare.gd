extends SceneTree
## 密度 / 叶宽对照预览（只读对照，不改默认值）。
## 窗口模式运行：Godot --path . --script res://tools/grass_density_compare.gd
## 输出 baseline/grass_density_compare/ 下 6 张同机位截图。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_density_compare"
const GrassScatter := preload("res://scripts/GrassScatter.gd")

var COMBOS: Array = [
	{"name": "01_current_100", "l1": false, "d": 1.0},
	{"name": "02_current_050", "l1": false, "d": 0.5},
	{"name": "03_current_025", "l1": false, "d": 0.25},
	{"name": "04_l1blade_100", "l1": true,  "d": 1.0},
	{"name": "05_l1blade_050", "l1": true,  "d": 0.5},
	{"name": "06_l1blade_025", "l1": true,  "d": 0.25},
]

var _cam: Camera3D
var _sun: DirectionalLight3D
var _scatter = null
var _idx: int = -1
var _f: int = 0
var _base_y: float = 0.0
var _diag: Dictionary = {}
var _spawn: Vector2 = Vector2(-94000.0, 170800.0)


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var di := Image.new()
	di.load("E:/GodotProjects/TerrainGenrator/assets/density_map.png")
	var hi := Image.new()
	hi.load("E:/GodotProjects/TerrainGenrator/assets/height_map.png")
	_diag["dimg"] = ImageTexture.create_from_image(di)
	_diag["himg"] = ImageTexture.create_from_image(hi)
	_base_y = 579.772495 + hi.get_pixel(128, 128).r * 87.121582

	_cam = Camera3D.new()
	_cam.fov = 70.0
	_cam.near = 0.1
	_cam.far = 400.0
	root.add_child(_cam)
	_cam.make_current()
	# 同机位：眼平视略低头，兼顾近处单株形状 + 远处整体密度
	_cam.global_position = Vector3(_spawn.x, _base_y + 1.8, _spawn.y)
	_cam.rotation_degrees = Vector3(-14.0, -18.0, 0.0)

	_sun = DirectionalLight3D.new()
	_sun.light_energy = 1.5
	_sun.rotation_degrees = Vector3(-32.0, 205.0, 0.0)
	root.add_child(_sun)
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.62, 0.74, 0.88)
	e.ambient_light_color = Color(1, 1, 1)
	e.ambient_light_energy = 0.5
	env.environment = e
	root.add_child(env)
	_next()


func _next() -> void:
	if _scatter != null:
		root.remove_child(_scatter)
		_scatter.free()
		_scatter = null
	_idx += 1
	if _idx >= COMBOS.size():
		var fp: FileAccess = FileAccess.open(OUT + "/compare_report.txt", FileAccess.WRITE)
		if fp != null:
			var txt: String = ""
			for k: String in _diag.keys():
				txt += k + "=" + str(_diag[k]) + "\n"
			fp.store_string(txt)
			fp.close()
		print("COMPARE done")
		quit(0)
		return
	var c: Dictionary = COMBOS[_idx]
	var s := Node3D.new()
	s.set_script(GrassScatter)
	s.set("terrain_rect", Rect2(-94128.0, 170672.0, 256.0, 256.0))
	s.set("density_map", _diag["dimg"])
	s.set("height_map", _diag["himg"])
	s.set("use_l1_blade", bool(c["l1"]))
	s.set("preview_density", float(c["d"]))
	s.set("frustum_cull", false)   # 全量渲染，保证同机位可比
	root.add_child(s)
	_scatter = s
	_f = 0
	print("COMPARE start ", c["name"], " l1=", c["l1"], " density=", c["d"])


func _settled() -> bool:
	if _scatter == null:
		return false
	var st: Dictionary = _scatter.call("stats")
	var vis: Array = st["tiers"]
	var pck: Array = st["packed"]
	var uploaded: bool = int(vis[0]) == int(pck[0]) and int(vis[1]) == int(pck[1]) and int(vis[2]) == int(pck[2])
	return not bool(st["busy"]) and int(st["total"]) > 1000 and uploaded


func _process(_delta: float) -> bool:
	_f += 1
	if _idx < 0 or _idx >= COMBOS.size():
		return false
	if _settled() and _f > 6:
		var name: String = str(COMBOS[_idx]["name"])
		var st: Dictionary = _scatter.call("stats")
		var img: Image = root.get_viewport().get_texture().get_image()
		if img != null:
			img.save_png(OUT + "/" + name + ".png")
		_diag[name] = "l1=%s density=%s tiers=%s total=%s" % [
			str(COMBOS[_idx]["l1"]), str(COMBOS[_idx]["d"]), str(st["tiers"]), str(st["total"])]
		print("COMPARE shot ", name, " tiers=", st["tiers"])
		_next()
	return false
