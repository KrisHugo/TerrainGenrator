extends SceneTree
var _main: Node
var _world
var _player
var _scatter
var _f := 0
var _phase := 0
var _conf_idx := 0
const OUT := "E:/GodotProjects/TerrainGenrator/baseline/unify/"
const CONFIGS := [
	{"name": "gsh_all", "l0": true, "l1": true, "l2": true},
	{"name": "gsh_l1l2", "l0": false, "l1": true, "l2": true},
	{"name": "gsh_l2", "l0": false, "l1": false, "l2": true},
	{"name": "gsh_l01", "l0": true, "l1": true, "l2": false},
	{"name": "gsh_none", "l0": false, "l1": false, "l2": false},
]

func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")

func _settled() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty(): return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null: return false
	if bool(_world._decor_busy) or (_world._decor_lists as Dictionary).is_empty(): return false
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		return false
	var st: Dictionary = _scatter.stats()
	return not bool(st.get("busy", true)) and bool(st.get("gpu_ready", false)) and int(st.get("gpu_ring_missing", 99)) == 0 and int(st.get("gpu_dense_pending", 99)) == 0

func _apply_conf(cfg: Dictionary) -> void:
	var rings: Array = _scatter.get("_gpu_rings")
	var flags := [bool(cfg["l0"]), bool(cfg["l1"]), bool(cfg["l2"])]
	for t in range(rings.size()):
		(rings[t]["node"] as MultiMeshInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if flags[t] else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

func _shot(name: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	img.save_png(OUT + name + ".png")
	print("SHOT ", name)

func _process(_delta: float) -> bool:
	_f += 1
	if _f > 2000:
		print("TIMEOUT phase=", _phase); quit(1); return true
	if _phase == 0:
		if _settled():
			_player.set("flying", true)
			var h: float = _world.ring_height_at(-94000.0, 170800.0)
			_player.global_position = Vector3(-94000.0, h + 2.4, 170800.0)
			_player.set("_yaw", deg_to_rad(41.0))
			_player.set("_pitch", deg_to_rad(-28.0))
			for m: ShaderMaterial in _scatter.get("_mats"):
				m.set_shader_parameter("time_override", 0.0)
			_phase = 1; _f = 0
		return false
	if _phase == 1:
		if _f == 30 and _settled():
			_apply_conf(CONFIGS[0])
			_phase = 2; _f = 0
		return false
	if _phase == 2:
		if _f == 10:
			_shot(CONFIGS[_conf_idx]["name"])
			_conf_idx += 1
			if _conf_idx >= CONFIGS.size():
				# 顺便测试 Sun 阴影质量参数
				_conf_idx = 0
				var sun: DirectionalLight3D = _main.get_node("Sun")
				sun.shadow_normal_bias = 0.35
				sun.shadow_bias = 0.02
				sun.shadow_blur = 2.0
				sun.directional_shadow_max_distance = 90.0
				_apply_conf(CONFIGS[0])
				_phase = 3; _f = 0
				return false
			_apply_conf(CONFIGS[_conf_idx])
			_f = 0
		return false
	if _phase == 3:
		if _f == 10:
			_shot("gsh_all_tuned")
			print("PROBE GRASS SHADOWS DONE")
			quit(0); return true
		return false
	return false
