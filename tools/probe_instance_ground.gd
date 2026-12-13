extends SceneTree
## 诊断：对比 GrassScatter 实例高度与地形碰撞面高度。
var _main: Node
var _world
var _high
var _f: int = 0
var _done: bool = false

func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_high = _main.get_node("HighDensityGrass")

func _process(_d: float) -> bool:
	if _done:
		return true
	_f += 1
	if _f < 8:
		return false
	var st: Dictionary = _high.stats()
	if not bool(st.get("active", false)) or int(st.get("total", 0)) < 100000:
		return false
	_done = true
	var sc: Node = _high.scatter
	var nodes: Array = sc.get("_nodes")
	var space: PhysicsDirectSpaceState3D = _main.get_world_3d().direct_space_state
	for ti in range(3):
		var mm: MultiMesh = nodes[ti].multimesh
		var n: int = mini(mm.visible_instance_count, 12)
		for k in range(n):
			var xf: Transform3D = mm.get_instance_transform(k)
			var o: Vector3 = xf.origin
			var q := PhysicsRayQueryParameters3D.create(
				Vector3(o.x, o.y + 80.0, o.z), Vector3(o.x, o.y - 80.0, o.z))
			var hit: Dictionary = space.intersect_ray(q)
			var surf: float = float(hit.get("position", Vector3(o.x, NAN, o.z)).y)
			print("PROBE tier=%d k=%d pos=(%.1f,%.2f,%.1f) surf=%.2f delta=%.2f" % [
				ti, k, o.x, o.y, o.z, surf, o.y - surf])
	quit(0)
	return true
