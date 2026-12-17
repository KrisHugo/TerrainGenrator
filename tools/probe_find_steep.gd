extends SceneTree
var _main: Node
var _world
var _f := 0
func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
func _process(_d: float) -> bool:
	_f += 1
	if _f < 3: return false
	var sp := Vector2(-94000.0, 170800.0)
	var best_s := 0.0
	var best := sp
	for i in range(-18, 19):
		for j in range(-18, 19):
			var x: float = sp.x + float(i) * 300.0
			var z: float = sp.y + float(j) * 300.0
			var h0: float = _world.ground_height(x, z)
			var hx: float = _world.ground_height(x + 30.0, z)
			var hz: float = _world.ground_height(x, z + 30.0)
			var sl: float = Vector2(hx - h0, hz - h0).length() / 30.0
			if sl > best_s and sl < 3.0:
				best_s = sl
				best = Vector2(x, z)
	print("STEEP point=", best, " tan=", round(best_s * 100.0) / 100.0, " deg=", round(rad_to_deg(atan(best_s))))
	quit(); return true
