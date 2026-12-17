extends SceneTree
var _main: Node
var _f := 0
func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
func _process(_d: float) -> bool:
	_f += 1
	if _f == 3:
		_main.call("_apply_theme", "dusk")
		var w = _main.get_node("TerrainWorld")
		for m in [w._water_near_mat, w._water_far_mat]:
			print("WATER_PARAMS shallow=", m.get_shader_parameter("water_shallow"),
					" mid=", m.get_shader_parameter("water_mid"),
					" deep=", m.get_shader_parameter("water_deep"),
					" sky=", m.get_shader_parameter("sky_col"),
					" fog=", m.get_shader_parameter("fog_color"),
					" sun=", m.get_shader_parameter("sun_dir"),
					" fog_near=", m.get_shader_parameter("fog_near"),
					" near_patch=", m.get_shader_parameter("near_patch"))
	if _f > 10:
		quit(); return true
	return false
