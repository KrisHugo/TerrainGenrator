extends SceneTree
## 只读诊断：64m 块重建里 height grid 与 density grid 各自占多少墙钟。
## 用法：Godot --headless --path . --script res://tools/diag_grid_cost.gd

const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const REPS: int = 5

var _main: Node
var _world
var _scatter
var _frame: int = 0


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _process(_delta: float) -> bool:
	_frame += 1
	if _frame == 1:
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
		var pos := Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
		_main.get_node("Player").global_position = pos
		_world.center = Vector2(pos.x, pos.z)
		_world.recentre(true)
		return false
	if _frame < 20 or not _rings_ready() or _scatter == null:
		return false
	if bool(_scatter.get("_busy")) or int(_scatter.get("_total")) <= 0:
		return false
	var h: Array = []
	var d: Array = []
	for i in range(REPS):
		var t0: int = Time.get_ticks_usec()
		_scatter.call("_build_height_grid")
		h.append((Time.get_ticks_usec() - t0) / 1000.0)
		var t1: int = Time.get_ticks_usec()
		_scatter.call("_build_density_grid")
		d.append((Time.get_ticks_usec() - t1) / 1000.0)
	h.sort()
	d.sort()
	var n: int = maxi(_scatter.get("_grid_n"), 2)
	print("GRIDCOST n=%dx%d height_ms=%.1f density_ms=%.1f total_ms=%.1f height_share=%.0f%%" % [
		n, n, float(h[REPS / 2]), float(d[REPS / 2]),
		float(h[REPS / 2]) + float(d[REPS / 2]),
		100.0 * float(h[REPS / 2]) / maxf(float(h[REPS / 2]) + float(d[REPS / 2]), 0.001)])
	print("GRIDCOST samples height=%s density=%s" % [str(h), str(d)])
	quit()
	return true
