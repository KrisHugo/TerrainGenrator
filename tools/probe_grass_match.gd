extends SceneTree
var _main: Node
var _world
var _player
var _scatter
var _f := 0
var _phase := 0
func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate(); root.add_child(_main)
	_world = _main.get_node("TerrainWorld"); _player = _main.get_node("Player")
func _settled() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty(): return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null: return false
	if bool(_world._decor_busy) or (_world._decor_lists as Dictionary).is_empty(): return false
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity"); return false
	var st: Dictionary = _scatter.stats()
	return not bool(st.get("busy", true)) and bool(st.get("gpu_ready", false)) and int(st.get("gpu_ring_missing", 99)) == 0 and int(st.get("gpu_dense_pending", 99)) == 0
func _shot(n: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	img.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/" + n + ".png")
func _process(_d: float) -> bool:
	_f += 1
	if _f > 1500:
		print("TIMEOUT"); quit(1); return true
	if _phase == 0:
		if _settled():
			# freeze all animation
			_main.set_process(false); _world.set_process(false); _scatter.set_process(false)
			_player.set("flying", true)
			var h: float = _world.ring_height_at(-94000.0, 170800.0)
			_player.global_position = Vector3(-94000.0, h + 14.0, 170800.0)
			_player.set("_yaw", deg_to_rad(41.0)); _player.set("_pitch", deg_to_rad(-16.0))
			_phase = 1; _f = 0
		return false
	if _phase == 1:
		if _f == 10:
			# let camera update once, then re-freeze
			_shot("gm_on")
			for ring in _scatter.get("_gpu_rings"):
				(ring["node"] as MultiMeshInstance3D).visible = false
			# hide sparse decor grass too
			for u in _world._decor_buffers.get("grass", []):
				(u["body"] as MultiMeshInstance3D).visible = false
				(u["hull"] as MultiMeshInstance3D).visible = false
			_phase = 2; _f = 0
		return false
	if _phase == 2:
		if _f == 6:
			_shot("gm_off")
			print("GMATCH DONE")
			quit(0); return true
		return false
	return false
