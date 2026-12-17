extends SceneTree
var _main: Node
var _world
var _player
var _scatter
var _f := 0
var _phase := 0
var _ready := false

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

func _shoot(name: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	img.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/" + name + ".png")
	print("SHOT ", name)

func _place(xz: Vector2, lift: float, yaw: float, pitch: float) -> void:
	_player.set("flying", true)
	var h: float = _world.ring_height_at(xz.x, xz.y)
	if is_nan(h): h = _world.ground_height(xz.x, xz.y)
	_player.global_position = Vector3(xz.x, maxf(h, _world.sea) + lift, xz.y)
	_player.set("_yaw", deg_to_rad(yaw))
	_player.set("_pitch", deg_to_rad(pitch))
	_world.center = xz
	_world.recentre()

func _set_cast(kind: String, on: bool) -> void:
	for r: Dictionary in _world._decor_buffers.get(kind, []):
		(r["body"] as MultiMeshInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if on else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

func _process(_delta: float) -> bool:
	_f += 1
	if _f > 1500:
		print("TIMEOUT phase=", _phase); quit(1); return true
	if _phase == 0:
		if _settled():
			_place(Vector2(-94000.0, 170800.0), 1.8, 41.0, -12.0)
			for m: ShaderMaterial in _scatter.get("_mats"):
				m.set_shader_parameter("time_override", 0.0)
			_phase = 1; _f = 0
		return false
	if _phase == 1:
		if _f == 30 and _settled():
			_shoot("_sh_all")
			_main.get_node("Sun").shadow_enabled = false
			_phase = 2; _f = 0
		return false
	if _phase == 2:
		if _f == 6:
			_shoot("_sh_sun_off")
			_main.get_node("Sun").shadow_enabled = true
			_set_cast("tree", false)
			_set_cast("rock", false)
			_phase = 3; _f = 0
		return false
	if _phase == 3:
		if _f == 6:
			_shoot("_sh_nottree")
			_set_cast("tree", true); _set_cast("rock", true)
			for ring in _scatter.get("_gpu_rings"):
				(ring["node"] as MultiMeshInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			_phase = 4; _f = 0
		return false
	if _phase == 4:
		if _f == 6:
			_shoot("_sh_nograss")
			print("PROBE SHADOW DONE")
			quit(0); return true
		return false
	return false
