extends SceneTree
## P9 飓风视觉对照：固定相机，用 time_override 抓"平静"与"飓风峰值"两帧。
## 用法：Godot --path . --script res://tools/shot_hurricane_p9.gd --resolution 960x540

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/p9_check"
var _main: Node
var _high: Node
var _world
var _f: int = 0
var _step: int = 0
var _done: bool = false
var _t: float = 0.0


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_high = _main.get_node("HighDensityGrass")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _grass_settled() -> bool:
	if _high.scatter == null or not is_instance_valid(_high.scatter):
		return false
	var g: Dictionary = _high.call("stats")
	if bool(g.get("busy", false)):
		return false
	var tiers: Array = g.get("tiers", [0])
	var packed: Array = g.get("packed", [0])
	for i in range(mini(tiers.size(), packed.size())):
		if int(tiers[i]) != int(packed[i]):
			return false
	for d: int in (g.get("dirty", [0]) as Array):
		if int(d) > 0:
			return false
	return true


func _set_time(t: float) -> void:
	# 找一个 hurricane_envelope>0.9 的峰值时刻与一个平静时刻
	for m: ShaderMaterial in (_high.scatter.get("_mats") as Array):
		m.set_shader_parameter("time_override", t)
	# 同步冻结 P5 草层与天空（保持一致）
	var fm: ShaderMaterial = _world._grass_field_mat
	if fm != null:
		fm.set_shader_parameter("time", t)
		fm.set_shader_parameter("hurricane_on", 0.0)  # P5 层关掉，只对比高密度草海


func _process(_delta: float) -> bool:
	if _done:
		return true
	_f += 1
	if _f < 8 or not _rings_ready():
		return false
	if _step == 0:
		if not _grass_settled():
			return false
		_main.set_process(false)  # 冻结主场景自动时间写入，grass 由 time_override 控
		_set_time(6.2)  # 平静
		root.get_viewport().get_texture().get_image().save_png(OUT + "/hurricane_calm.png")
		print("SHOT hurricane_calm")
		_step = 1
		return false
	if _step == 1:
		if _f < 20:
			return false
		# 周期 1 的哈希 fire=1，峰值 t=(1+0.709)*54≈92.5
		_set_time(92.53)
		root.get_viewport().get_texture().get_image().save_png(OUT + "/hurricane_peak.png")
		print("SHOT hurricane_peak")
		_done = true
		quit(0)
	return false
