extends SceneTree
## P10（P1）只读探针：打印四档 GPU 常驻环带的池大小、配额纹理摘要与材质参数。
## 注意：实例缓冲现在只有恒等矩阵占位，真实位置由 grass_wind 顶点着色器现算，
## 所以不能再用 MultiMesh.get_instance_transform() 读草株位置（见 verify_gpu_tier0 的 CPU 公式镜像）。

var _n: Node
var _f: int = 0

func _init() -> void:
	var scene: PackedScene = load("res://Main.tscn")
	_n = scene.instantiate()
	root.add_child(_n)

func _process(_delta: float) -> bool:
	_f += 1
	if _f < 2200:
		return false
	var hg: Node = _n.get_node_or_null("HighDensityGrass")
	var sc: Node = hg.get_node_or_null("GrassScatterHighDensity") if hg else null
	if sc == null:
		print("SCAT_INST no scatter")
		quit()
		return true
	var stats: Dictionary = sc.call("stats")
	print("SCAT_INST stats=", stats)
	var rings: Array = sc.get("_gpu_rings")
	for t in range(rings.size()):
		var ring: Dictionary = rings[t]
		var mm: MultiMesh = ring["mm"]
		var data: PackedFloat32Array = ring["data"]
		var sample: Array = []
		for i in range(mini(data.size() / 4, 3)):
			sample.append([roundi(data[i * 4]), roundi(data[i * 4 + 1]), roundi(data[i * 4 + 2])])
		print("SCAT_INST tier", t, " cells=", (ring["cells"] as Array).size(),
				" stride=", ring["stride"], " seats=", ring["seats"], " pool=", ring["pool"],
				" mm=", mm.instance_count, "/", mm.visible_instance_count,
				" instances=", ring["instances"], " origin=", ring["origin"],
				" texel0..2=", sample)
	var mats: Array = sc.get("_mats")
	for t in range(mats.size()):
		var m: ShaderMaterial = mats[t]
		print("SCAT_INST mat", t, " gpu_mode=", m.get_shader_parameter("gpu_mode"),
				" stride=", m.get_shader_parameter("gpu_stride"),
				" seats=", m.get_shader_parameter("gpu_seats"),
				" ring_cells=", m.get_shader_parameter("gpu_ring_cells"),
				" cam_cell=", m.get_shader_parameter("gpu_cam_cell"),
				" root=", m.get_shader_parameter("root_color"),
				" wind_enabled=", m.get_shader_parameter("wind_enabled"))
	quit()
	return true
