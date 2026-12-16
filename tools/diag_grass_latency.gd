extends SceneTree
## P10（P1）草地冷启动到全环就绪的分阶段墙钟（只读）。
## 输出：scatter 节点出现 → 高度网格纹理上传(gpu_ready) → 密度预取完成 →
## 四档 609 格全部 ready_ratio=1.0 的时刻，以及首轮网格重建耗时。
## 用法：Godot --path . --resolution 1280x720 --script res://tools/diag_grass_latency.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_latency_p1.txt"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)

var _main: Node
var _world
var _player
var _scatter
var _ref_us: int = 0
var _placed: bool = false
var _t_node: int = -1
var _t_grid: int = -1
var _t_dense: int = -1
var _t_ring: int = -1
var _t_ready: int = -1
var _gen0: int = -1
var _grid_ms: int = 0
var _frame: int = 0
var _done: bool = false


func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_ref_us = Time.get_ticks_usec()


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _all_ready(cam: Vector2i) -> int:
	var bad: int = 0
	for ring: Dictionary in (_scatter.get("_gpu_rings") as Array):
		for o: Vector2i in (ring["cells"] as Array):
			if float(_scatter.call("ready_ratio", cam + o)) < 0.999:
				bad += 1
	return bad


func _process(_delta: float) -> bool:
	if _done:
		return true
	_frame += 1
	if _frame > 6000:
		print("GRASS_LATENCY timeout")
		quit(1)
		return true
	var now: int = Time.get_ticks_usec()
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		if _scatter != null:
			_t_node = now
		return false
	if not _placed:
		var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
		_player.global_position = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
		_world.center = Vector2(SPAWN.x, SPAWN.z)
		_world.recentre(true)
		_placed = true
		return false
	var st: Dictionary = _scatter.stats()
	if _t_grid < 0 and bool(st.get("gpu_ready", false)):
		_t_grid = now
		_gen0 = int(st.get("generation", 0))
		_grid_ms = int(st.get("grid_ms", 0))
	if _t_dense < 0 and int(st.get("gpu_dense_cached", 0)) >= 841 and int(st.get("gpu_dense_pending", 1)) == 0:
		_t_dense = now
	if _t_ring < 0 and not bool(st.get("busy", true)) and int(st.get("gpu_ring_missing", 1)) == 0 \
			and int(st.get("total", 0)) > 0:
		_t_ring = now
	if _t_ring >= 0 and _rings_ready() and bool(st.get("gpu_ready", false)):
		var cam: Vector2i = st.get("gpu_cam_cell", Vector2i(99999, 99999))
		if cam.x != 99999 and _all_ready(cam) == 0:
			_t_ready = now
			_finish()
			return true
	return false


func _ms(t: int) -> String:
	if t < 0:
		return "n/a"
	return "%.0f" % (float(t - _ref_us) / 1000.0)


func _finish() -> void:
	_done = true
	var line: String = "GRASS_LATENCY node=%sms grid_upload=%sms dense_prefetch=%sms ring_built=%sms all_609_ready=%sms grid_first_ms=%d" % [
		_ms(_t_node), _ms(_t_grid), _ms(_t_dense), _ms(_t_ring), _ms(_t_ready), _grid_ms]
	print(line)
	var fp: FileAccess = FileAccess.open(OUT, FileAccess.WRITE)
	if fp != null:
		fp.store_string(line + "\n")
		fp.close()
	quit(0)
