extends SceneTree
var _main: Node
var _world
var _f := 0
func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	_world = _main.get_node("TerrainWorld")
	_world.set("use_gpu_displacement", false)
	root.add_child(_main)
func _process(_d: float) -> bool:
	_f += 1
	if _f > 500:
		var img: Image = root.get_viewport().get_texture().get_image()
		if img != null: img.save_png("E:/GodotProjects/TerrainGenrator/baseline/unify/probe_cpu.png")
		var any_cpu := false
		for r in _world._rings:
			if r.get("cpu_mat") != null: any_cpu = true
		print("CPU PROBE DONE cpu_mat=", any_cpu, " gen=", _world._generation_count)
		quit(0); return true
	return false
