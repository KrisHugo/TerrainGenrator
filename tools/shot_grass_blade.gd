extends SceneTree
## 任务 1 验收录制：需要带窗口运行（纯 headless 下 get_texture() 为 null）。
## 用法：Godot --path . --script res://tools/shot_grass_blade.gd
## 产出 baseline/grass_blade/：5 张角度/调试截图 + 24 帧环绕动图源帧 + 元数据。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_blade"
const Blade := preload("res://scripts/GrassBladeMesh.gd")

var _preview: Node3D
var _cam: Camera3D
var f: int = 0
var _done: bool = false
var _anim_base: int = 54
var _anim_frames: int = 24

var _shots: Array = [
	{"at": 8, "view": 0, "debug": 0, "name": "01_front_ortho"},
	{"at": 16, "view": 1, "debug": 0, "name": "02_threequarter"},
	{"at": 24, "view": 2, "debug": 0, "name": "03_side_curve"},
	{"at": 32, "view": 0, "debug": 1, "name": "04_wind_mask"},
	{"at": 40, "view": 0, "debug": 2, "name": "05_smooth_normals"},
]


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://tools/grass_blade_preview.tscn") as PackedScene
	_preview = packed.instantiate()
	root.add_child(_preview)
	_cam = _preview.get_node("CameraOrtho") as Camera3D
	print("BLADE SHOT preview ready")


func _save(name: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	if img == null:
		printerr("BLADE SHOT null image: ", name)
		return
	img.save_png(OUT + "/" + name + ".png")
	print("BLADE SHOT ", name)


func _write_meta() -> void:
	var info: Dictionary = Blade.inspect(Blade.build())
	var lines: Array[String] = []
	lines.append("=== 场景树 (tools/grass_blade_preview.tscn) ===")
	lines.append("GrassBladePreview  [Node3D]  script=res://tools/GrassBladePreview.gd")
	lines.append("  ├─ Blade           [MeshInstance3D]  mesh=GrassBladeMesh.build()  material_override=preview shader")
	lines.append("  ├─ CameraOrtho     [Camera3D]  projection=ORTHOGONAL  size=1.55m  near=0.01  far=100")
	lines.append("  ├─ Sun             [DirectionalLight3D]  energy=1.0")
	lines.append("  └─ WorldEnvironment [WorldEnvironment]  background=(0.10,0.13,0.17)")
	lines.append("")
	lines.append("=== Inspector 关键参数 ===")
	lines.append("GrassBladeMesh.WIDTH        = %.3f m" % Blade.WIDTH)
	lines.append("GrassBladeMesh.HEIGHT       = %.3f m" % Blade.HEIGHT)
	lines.append("GrassBladeMesh.SEGMENTS     = %d" % Blade.SEGMENTS)
	lines.append("GrassBladeMesh.BLADE_COUNT  = %d (十字交叉)" % Blade.BLADE_COUNT)
	lines.append("GrassBladeMesh.BEND_IN/OUT  = %.3f / %.3f m" % [Blade.BEND_IN, Blade.BEND_OUT])
	lines.append("vertices / triangles        = %d / %d" % [int(info["vertices"]), int(info["triangles"])])
	lines.append("COLOR.r  root / tip         = %.3f / %.3f (风 mask)" % [float(info["color_r_root"]), float(info["color_r_tip"])])
	lines.append("UV.y     root / tip         = %.3f / %.3f" % [float(info["uv_y_root"]), float(info["uv_y_tip"])])
	lines.append("NORMAL tip                  = %s" % str(info["tip_normal"]))
	lines.append("AABB (w,h,d)                = %s" % str(info["aabb_size"]))
	lines.append("silhouette aspect (h/w)     = %.3f  (目标 1:10)" % float(info["aspect"]))
	lines.append("max adjacent ring normal    = %.2f deg (平滑非 flat)" % float(info["max_ring_normal_angle_deg"]))
	var fp: FileAccess = FileAccess.open(OUT + "/scene_tree_and_inspector.txt", FileAccess.WRITE)
	if fp != null:
		for ln: String in lines:
			fp.store_string(ln + "\n")
		fp.close()


func _process(_delta: float) -> bool:
	if _done:
		return true
	f += 1
	for s: Dictionary in _shots:
		# shader uniform 更新晚一帧生效：先在 at-1 设置，at 帧再截图。
		if f == int(s["at"]) - 1:
			_preview.call("apply_view", int(s["view"]))
			_preview.call("set_debug", int(s["debug"]))
		if f == int(s["at"]):
			_save(str(s["name"]))
	if f == _anim_base - 1:
		_preview.call("set_debug", 0)
	if f >= _anim_base and f < _anim_base + _anim_frames:
		var phase: float = float(f - _anim_base) / float(_anim_frames) * TAU
		var pos: Vector3 = Vector3(cos(phase) * 2.4, 0.62 + 0.35 * sin(phase * 0.5), sin(phase) * 2.4)
		_cam.look_at_from_position(pos, Vector3(0.0, 0.6, 0.0), Vector3.UP)
		_save("anim_%03d" % (f - _anim_base))
	if f == _anim_base + _anim_frames:
		_preview.call("set_debug", 0)
		_write_meta()
		print("BLADE SHOTS DONE")
		_done = true
		quit(0)
	return false
