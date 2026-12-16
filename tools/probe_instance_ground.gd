extends SceneTree
## P10（P1）只读探针：抽检 CPU 解析配额点集的落点高度与地形高度是否一致。
## GPU 常驻环带的位置公式与 CPU quota 点集逐式一致（verify_gpu_tier0 逐点验证），
## 所以这里用 CPU 点集检查高度网格插值是否贴合地形。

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
	if not bool(st.get("active", false)) or int(st.get("total", 0)) < 100000 \
			or not bool(st.get("gpu_ready", false)):
		return false
	_done = true
	var sc: Node = _high.scatter
	var cam: Vector2i = sc.get("_gpu_cam_cell")
	for t in range(4):
		var ring: Dictionary = sc.get("_gpu_rings")[t]
		var picked: int = 0
		for o: Vector2i in (ring["cells"] as Array):
			if picked >= 3:
				break
			var cell: Vector2i = cam + o
			var pts: PackedFloat32Array = sc.call("_runtime_chunk_points_quota", cell, t, {})
			if pts.size() < 2:
				continue
			for k in range(mini(3, pts.size() / 2)):
				var wx: float = pts[k * 2]
				var wz: float = pts[k * 2 + 1]
				var q: Vector3 = sc.call("_grid_query_hg", wx, wz, sc.get("_hg_data"),
						int(sc.get("_hg_cur_n")), sc.get("terrain_rect"))
				var surf: float = _world.ground_height(wx, wz)
				print("PROBE tier=%d cell=%s k=%d pos=(%.1f,%.2f,%.1f) surf=%.2f delta=%.2f" % [
					t, str(cell), k, wx, q.x, wz, surf, q.x - surf])
			picked += 1
	quit(0)
	return true
