extends SceneTree
var _main: Node
var _world
var _player
var _f := 0
var _switched := false
func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")

func _process(_delta: float) -> bool:
	_f += 1
	if _f > 1500:
		print("TIMEOUT"); quit(1); return true
	if not _switched:
		if _f == 120:
			var hg = _main.get_node("HighDensityGrass")
			hg.set("user_enabled", false)
			_switched = true
			_f = 0
		return false
	if _f == 180:
		_player.set("flying", true)
		var h: float = _world.ring_height_at(-94000.0, 170800.0)
		_player.global_position = Vector3(-94000.0, h + 2.0, 170800.0)
		_player.set("_yaw", deg_to_rad(41.0))
		_player.set("_pitch", deg_to_rad(-10.0))
		# 等 P5 草块生成
	if _f == 400:
		var img: Image = root.get_viewport().get_texture().get_image()
		if img != null: img.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/probe_p5.png")
		print("P5 field count=", _world._last_grass_field_count, " chunks=", _world._grass_field_chunks.size(), " decor=", _world._last_decor_count)
		quit(0); return true
	return false
