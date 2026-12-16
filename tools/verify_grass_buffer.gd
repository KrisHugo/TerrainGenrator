extends SceneTree
## P10（P2）实例池与环带配额纹理契约校验（只读）。
##
## 草的实例缓冲只是「恒等矩阵占位 + 固定池大小」：真正的位置/姿态/高度由顶点着色器
## 按 INSTANCE_ID → 环带格(ci) × 格内席位(k) 现算。所以这里锁四件事：
##  1) 共 5 条环带：近景四档池 = 环带格数 × ceil(1600/stride)；300m 远带（24m 粗格）池 = 粗格数 × 48；
##     缓冲全为恒等矩阵（启动一次后不再写）；
##  2) 每档环带配额纹理是 N×1 RGBAF：第 i 个 texel 的 (r,g,b) = (格相对偏移 dx, dz, 配额 n0)，
##     近景 n0 与 CoverageField 逐格一致；远带 n0 = round(n8×48/1600)（n8=粗格中心 8m 格密度）；
##  3) 高度/法线/生长网格纹理已上传（n×n，n≥103，覆盖 300m 远带）；
##  4) stats 近景四档 tiers/packed、全部五档 total/gpu_ring_instances 与配额纹理汇总一致。
##
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/verify_grass_buffer.gd

const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const TILE: float = 8.0
const STEPS: Array[int] = [1, 2, 10, 30]
const EXPECT_CELLS: Array[int] = [25, 104, 244, 236]
const EXPECT_POOLS: Array[int] = [40000, 83200, 39040, 12744]
const EXPECT_FAR_CELLS: int = 528
const EXPECT_FAR_SEATS: int = 48
const MIN_GRID_N: int = 103

var _main: Node
var _world
var _scatter
var _frame: int = 0
var _fail: int = 0
var _checked: int = 0
var _done: bool = false
var _settle: int = 0


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _settled() -> bool:
	if _scatter == null or not is_instance_valid(_scatter):
		return false
	if not _rings_ready() or bool(_world._decor_busy):
		return false
	var st: Dictionary = _scatter.stats()
	if bool(st.get("busy", true)) or int(st.get("total", 0)) <= 0:
		return false
	if not bool(st.get("gpu_ready", false)):
		return false
	if int(st.get("gpu_ring_missing", 99)) > 0 or int(st.get("gpu_dense_pending", 99)) > 0:
		return false
	return true


func _fail_msg(msg: String) -> void:
	_fail += 1
	if _fail <= 12:
		print("BUFFER FAIL ", msg)


func _process(_delta: float) -> bool:
	if _done:
		return true
	_frame += 1
	if _frame > 3000:
		_fail_msg("timeout frame=%d" % _frame)
		_finish()
		return true
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _scatter == null or _frame == 1:
		return false
	if _frame == 2:
		var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
		_main.get_node("Player").global_position = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
		_world.center = Vector2(SPAWN.x, SPAWN.z)
		_world.recentre(true)
		return false
	if not _settled():
		_settle = 0
		return false
	_settle += 1
	if _settle < 8:
		return false
	_check_all()
	_done = true
	print("BUFFER_VERIFY checked=%d fail=%d %s" % [
			_checked, _fail, "[]" if _fail == 0 else "[见上方 FAIL]"])
	return true


func _finish() -> void:
	_done = true
	print("BUFFER_VERIFY checked=%d fail=%d %s" % [
			_checked, _fail, "[]" if _fail == 0 else "[见上方 FAIL]"])


func _check_all() -> void:
	var sc: Node = _scatter
	var st: Dictionary = sc.stats()
	var rings: Array = sc.get("_gpu_rings")
	var ws: int = int(_world.seed)
	var cam: Vector2i = Vector2i(st.get("gpu_cam_cell", Vector2i.ZERO))
	var counts: Array = []
	var sum_near: int = 0
	var all_counts: Array = []
	var sum_all: int = 0
	var pools: Array = []
	var cell_counts: Array = []
	if rings.size() != 5:
		_fail_msg("rings=%d != 5" % rings.size())
		return
	# ---- 近景四档 + 第 5 条 300m 远带 ----
	for t in range(rings.size()):
		var is_far: bool = t == 4
		var ring: Dictionary = rings[t]
		var cells: Array = ring["cells"]
		var stride: int = int(ring["stride"])
		var seats: int = int(ring["seats"])
		var pool: int = int(ring["pool"])
		all_counts.append(int(ring["instances"]))
		sum_all += int(ring["instances"])
		pools.append(pool)
		cell_counts.append(cells.size())
		if not is_far:
			counts.append(int(ring["instances"]))
			sum_near += int(ring["instances"])
			if cells.size() != EXPECT_CELLS[t]:
				_fail_msg("tier=%d cells=%d want=%d" % [t, cells.size(), EXPECT_CELLS[t]])
			if pool != EXPECT_POOLS[t] or seats != (1600 + stride - 1) / stride \
					or pool != cells.size() * seats:
				_fail_msg("tier=%d pool=%d want=%d seats=%d stride=%d" % [
						t, pool, EXPECT_POOLS[t], seats, stride])
		else:
			if cells.size() != EXPECT_FAR_CELLS or stride != 1 \
					or seats != EXPECT_FAR_SEATS or pool != cells.size() * seats \
					or absf(float(ring["cell_m"]) - 24.0) > 0.001:
				_fail_msg("far ring cells=%d stride=%d seats=%d pool=%d cell_m=%s" % [
						cells.size(), stride, seats, pool, str(ring["cell_m"])])
		# 固定实例池：MultiMesh 尺寸 + 全恒等矩阵缓冲
		var mm: MultiMesh = ring["mm"]
		if mm.instance_count != pool or mm.visible_instance_count != pool:
			_fail_msg("tier=%d multimesh count=%d/%d want=%d" % [
					t, mm.instance_count, mm.visible_instance_count, pool])
		var buf: PackedFloat32Array = mm.buffer
		if buf.size() != pool * 16:
			_fail_msg("tier=%d buffer size=%d want=%d" % [t, buf.size(), pool * 16])
		else:
			for i in range(pool):
				var o: int = i * 16
				_checked += 1
				if buf[o] != 1.0 or buf[o + 5] != 1.0 or buf[o + 10] != 1.0:
					_fail_msg("tier=%d pool[%d] not identity" % [t, i])
					break
		# 环带配额纹理：N×1 RGBAF，逐 texel = (dx, dz, n0, 1)
		var tex: ImageTexture = ring["tex"]
		if tex == null or ring["origin"] != cam:
			_fail_msg("tier=%d ring tex/origin not aligned (tex=%s origin=%s cam=%s)" % [
					t, str(tex != null), str(ring["origin"]), str(cam)])
			continue
		# 纹理尺寸查纹理本身；逐 texel 内容读同源 CPU 备份 ring["data"]
		# （headless dummy 渲染器不保证 ImageTexture.update 后可回读像素）。
		var tsz: Vector2 = tex.get_size()
		if tsz != Vector2(float(cells.size()), 1.0):
			_fail_msg("tier=%d ring tex size=%s want=%s" % [
					t, str(tsz), str(Vector2(float(cells.size()), 1.0))])
		var data: PackedFloat32Array = ring["data"]
		if data.size() != cells.size() * 4:
			_fail_msg("tier=%d ring data size=%d want=%d" % [
					t, data.size(), cells.size() * 4])
			continue
		var cam_key: Vector2i = ring.get("cam_key", cam)
		if is_far and cam_key != sc.call("_far_cell_of_cam", cam):
			_fail_msg("far cam_key=%s want=%s" % [str(cam_key), str(sc.call("_far_cell_of_cam", cam))])
		for i in range(cells.size()):
			var o: Vector2i = cells[i]
			var n0: int
			if is_far:
				var fg: Vector2i = cam_key + o
				var key: Vector2i = sc.call("_far_density_key", fg)
				n0 = int(sc.call("_far_n0_from_n8", int(sc.call("_gpu_dense_compute", key, ws))))
			else:
				n0 = int(sc.call("_gpu_dense_compute", cam + o, ws))
			var dx: int = roundi(data[i * 4])
			var dz: int = roundi(data[i * 4 + 1])
			var dn: int = roundi(data[i * 4 + 2])
			_checked += 1
			if dx != o.x or dz != o.y or dn != n0:
				_fail_msg("tier=%d cell[%d] data=(%d,%d,%d) want=(%d,%d,%d)" % [
						t, i, dx, dz, dn, o.x, o.y, n0])
				break
	# stats 与环带汇总一致
	if st.get("tiers", []) != counts or st.get("packed", []) != counts:
		_fail_msg("stats tiers/packed=%s/%s want=%s" % [
				str(st.get("tiers")), str(st.get("packed")), str(counts)])
	if int(st.get("total", 0)) != sum_all or int(st.get("gpu_ring_inst", -1)) != sum_all \
			or st.get("gpu_ring_instances", []) != all_counts \
			or int(st.get("far_instances", -1)) != int(all_counts[4]):
		_fail_msg("stats total=%d ring_inst=%d list=%s want_all=%d/%s" % [
				int(st.get("total", -1)), int(st.get("gpu_ring_inst", -2)),
				str(st.get("gpu_ring_instances")), sum_all, str(all_counts)])
	if int(st.get("near_instances", -1)) != int(counts[0]):
		_fail_msg("stats near_instances=%d want=%d" % [int(st.get("near_instances", -1)), int(counts[0])])
	var want_pools: Array = EXPECT_POOLS.duplicate()
	want_pools.append(EXPECT_FAR_CELLS * EXPECT_FAR_SEATS)
	if st.get("gpu_ring_pools", []) != want_pools:
		_fail_msg("stats pools=%s want=%s" % [str(st.get("gpu_ring_pools")), str(want_pools)])
	var want_cells: Array = EXPECT_CELLS.duplicate()
	want_cells.append(EXPECT_FAR_CELLS)
	if st.get("gpu_ring_cells", []) != want_cells:
		_fail_msg("stats cells=%s want=%s" % [str(st.get("gpu_ring_cells")), str(want_cells)])
	if int(st.get("far_cells", -1)) != EXPECT_FAR_CELLS or int(st.get("far_pool", -1)) != EXPECT_FAR_CELLS * EXPECT_FAR_SEATS \
			or not bool(st.get("far_enabled", false)) or int(st.get("far_missing", 1)) != 0:
		_fail_msg("stats far_* bad: cells=%d pool=%d enabled=%s missing=%d" % [
				int(st.get("far_cells", -1)), int(st.get("far_pool", -1)),
				str(st.get("far_enabled")), int(st.get("far_missing", -1))])
	# 远带密度预取：近邻 + 远带粗格键都已算好且与所需集合一致
	var needed: Dictionary = sc.get("_dens_needed")
	var cache: Dictionary = sc.get("_dens_cache")
	if needed.size() != int(st.get("gpu_dense_needed", -1)):
		_fail_msg("dense needed stat=%d actual=%d" % [int(st.get("gpu_dense_needed", -1)), needed.size()])
	var miss_needed: int = 0
	for k: Vector2i in needed:
		if not cache.has(k):
			miss_needed += 1
	if miss_needed != 0 or int(st.get("gpu_dense_pending", -1)) != 0:
		_fail_msg("dense needed=%d cached=%d miss=%d pending=%d" % [
				needed.size(), cache.size(), miss_needed, int(st.get("gpu_dense_pending", -1))])
	# 远带粗格中心密度键应在需求集合内（覆盖 300m：far_cells 全部粗格键）
	var far_ring: Dictionary = rings[4]
	var fc: Vector2i = sc.call("_far_cell_of_cam", cam)
	var far_key_miss: int = 0
	for o: Vector2i in (far_ring["cells"] as Array):
		var k: Vector2i = sc.call("_far_density_key", fc + o)
		if not cache.has(k):
			far_key_miss += 1
	if far_key_miss != 0:
		_fail_msg("far density keys missing=%d/%d" % [far_key_miss, (far_ring["cells"] as Array).size()])
	# 高度/法线/生长网格纹理
	var gtex: ImageTexture = sc.get("_gpu_grid_tex")
	if gtex == null:
		_fail_msg("gpu_grid_tex null")
	else:
		var gimg: Image = gtex.get_image()
		var gn: int = gimg.get_width() if gimg != null else -1
		if gimg == null or gn < MIN_GRID_N or gimg.get_height() != gn \
				or gimg.get_format() != Image.FORMAT_RGBAF:
			_fail_msg("grid image bad n=%d fmt=%d" % [
					gn, gimg.get_format() if gimg != null else -1])
	print("BUFFER tiers_pools=%s near_counts=%s all_counts=%s total=%d grid_n=%d" % [
			str(pools), str(counts), str(all_counts), sum_all, int(sc.get("_gpu_grid_tex_n"))])
