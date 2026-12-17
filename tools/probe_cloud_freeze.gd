extends SceneTree
var _main: Node
var _world
var _player
var _scatter
var _f := 0
var _phase := 0
var _T := 10.0

func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")

func _settled() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty():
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

func _mats() -> Array:
	var out: Array = []
	for r in _world._rings:
		for k in ["displace_mat", "cpu_mat"]:
			var m: ShaderMaterial = r.get(k) as ShaderMaterial
			if m != null: out.append(m)
	for kind in _world._decor_mats:
		out.append(_world._decor_mats[kind]); out.append(_world._decor_hull_mats[kind])
	out.append(_world._grass_field_mat)
	out.append(_world._water_near_mat); out.append(_world._water_far_mat)
	for m: ShaderMaterial in _scatter.get("_mats"): out.append(m)
	return out

func _apply(cs: float) -> void:
	_main.set_process(false)
	_world.set_process(false)
	_scatter.set_process(false)
	_player.set_physics_process(false)
	for m: ShaderMaterial in _mats():
		m.set_shader_parameter("time", _T)
		m.set_shader_parameter("cloud_shadow_strength", cs)
		if m == _main.get("_sky_mat") or true:
			pass
	var sky_mat: ShaderMaterial = _main.get("_sky_mat")
	if sky_mat != null:
		sky_mat.set_shader_parameter("time", _T)
		sky_mat.set_shader_parameter("sky_time", _T)

func _process(_delta: float) -> bool:
	_f += 1
	if _f > 1500:
		print("TIMEOUT"); quit(1); return true
	if _phase == 0:
		if _settled():
			_player.set("flying", true)
			var h: float = _world.ring_height_at(-94000.0, 170800.0)
			_player.global_position = Vector3(-94000.0, h + 300.0, 170800.0)
			_player.set("_yaw", deg_to_rad(41.0))
			_player.set("_pitch", deg_to_rad(-58.0))
			_world.center = Vector2(-94000.0, 170800.0)
			_world.recentre()
			_phase = 1; _f = 0
		return false
	if _phase == 1:
		if _f == 40 and _settled():
			_apply(0.0)
			_phase = 2; _f = 0
		return false
	if _phase == 2:
		if _f == 8:
			var img: Image = root.get_viewport().get_texture().get_image()
			img.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/probe_cloud_off.png")
			_apply(0.72)
			_phase = 3; _f = 0
		return false
	if _phase == 3:
		if _f == 8:
			var img2: Image = root.get_viewport().get_texture().get_image()
			img2.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/probe_cloud_on.png")
			print("PROBE CLOUD DONE")
			quit(0); return true
		return false
	return false
