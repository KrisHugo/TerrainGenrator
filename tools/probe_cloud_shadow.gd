extends SceneTree
var _main: Node
var _world
var _player
var _f := 0
var _phase := 0
var _scatter
func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
func _ready_sys() -> bool:
	if _world == null or is_nan(_world._center_committed.x):
		return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	if bool(_world._decor_busy) or (_world._decor_lists as Dictionary).is_empty():
		return false
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		return false
	var st: Dictionary = _scatter.stats()
	return not bool(st.get("busy", true)) and bool(st.get("gpu_ready", false)) and int(st.get("gpu_ring_missing", 99)) == 0 and int(st.get("gpu_dense_pending", 99)) == 0
func _set_cs(v: float) -> void:
	for r in _world._rings:
		var m: ShaderMaterial = r.get("displace_mat") as ShaderMaterial
		if m != null:
			m.set_shader_parameter("cloud_shadow_strength", v)
	for kind in _world._decor_mats:
		(_world._decor_mats[kind] as ShaderMaterial).set_shader_parameter("cloud_shadow_strength", v)
	for m: ShaderMaterial in _scatter.get("_mats"):
		m.set_shader_parameter("cloud_shadow_strength", v)
func _process(_delta: float) -> bool:
	_f += 1
	if _f > 1200:
		quit(1); return true
	if _phase == 0:
		if not _ready_sys(): return false
		_player.set("flying", true)
		_player.global_position = Vector3(-94000.0, _world.ring_height_at(-94000.0, 170800.0) + 42.0, 170800.0)
		_player.set("_pitch", deg_to_rad(-32.0))
		_player.set("_yaw", deg_to_rad(41.0))
		_set_cs(0.0)
		_phase = 1; _f = 0
		return false
	if _phase == 1:
		if _f == 20:
			var img: Image = root.get_viewport().get_texture().get_image()
			img.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/_probe_cs0.png")
			_set_cs(5.0)
			_phase = 2; _f = 0
		return false
	if _phase == 2:
		if _f == 20:
			var img2: Image = root.get_viewport().get_texture().get_image()
			img2.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/_probe_cs5.png")
			print("PROBE DONE")
			quit(0); return true
		return false
	return false
