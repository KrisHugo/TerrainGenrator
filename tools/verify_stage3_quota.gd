extends SceneTree
## 阶段 3 验收（S2 三档）：解析配额 A/B（同 cell、同 seed、同中心）。
##  1) 三档可见实例总量与 tier 分布对比（legacy 逐点拒绝 vs quota）；
##  2) 同 cell 内 L1/L2 必须是 tier0 同一序列的 stride 子集（1/8/32），姿态/色调不变；
##  3) 逐 cell 最近邻距离 mean/p05（无 clumping / 稀洞）。
## headless 可跑。

const TILE: float = 8.0
const NN_CELLS: int = 40
const NN_STRIDE: int = 3

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _fails: int = 0


func _check(ok: bool, name: String, detail: String) -> void:
	if ok:
		print("PASS ", name, " : ", detail)
	else:
		_fails += 1
		print("FAIL ", name, " : ", detail)


func _initialize() -> void:
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", 0.4014257)


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _settled() -> bool:
	if not _rings_ready() or _scatter == null or not is_instance_valid(_scatter):
		return false
	if bool(_world._decor_busy):
		return false
	return not bool(_scatter.get("_busy")) and int(_scatter.get("_total")) > 0


func _place() -> void:
	var spawn := Vector2(-94000.0, 170800.0)
	var gy: float = _world.ground_height(spawn.x, spawn.y)
	_player.global_position = Vector3(spawn.x, maxf(gy, _world.sea) + 1.8, spawn.y)
	_world.center = spawn
	_world.recentre(true)


func _pct(a: Array[float], q: float) -> float:
	if a.is_empty():
		return 0.0
	var s: Array[float] = a.duplicate()
	s.sort()
	return s[mini(int(float(s.size()) * q), s.size() - 1)]


## 每个点的最近邻距离：0.5m 分桶，查 3×3 邻桶。只抽查每 NN_STRIDE 株。
func _nn_stats(pts: PackedFloat32Array) -> Array[float]:
	var n: int = pts.size() / 2
	if n < 8:
		return []
	var bins: Dictionary = {}
	var bin_m: float = 0.5
	for i in range(n):
		var b: Vector2i = Vector2i(floori(pts[i * 2] / bin_m), floori(pts[i * 2 + 1] / bin_m))
		var arr: PackedInt32Array = bins.get(b, PackedInt32Array())
		arr.append(i)
		bins[b] = arr
	var out: Array[float] = []
	for i in range(0, n, NN_STRIDE):
		var p := Vector2(pts[i * 2], pts[i * 2 + 1])
		var b0: Vector2i = Vector2i(floori(p.x / bin_m), floori(p.y / bin_m))
		var best: float = 1e9
		for dz in range(-1, 2):
			for dx in range(-1, 2):
				var key: Vector2i = b0 + Vector2i(dx, dz)
				if not bins.has(key):
					continue
				var near: PackedInt32Array = bins[key]
				for j: int in near:
					if j == i:
						continue
					var q := Vector2(pts[j * 2], pts[j * 2 + 1])
					best = minf(best, p.distance_squared_to(q))
		if best < 1e8:
			out.append(sqrt(best))
	return out


func _tier_counts(sets: Array) -> Array[int]:
	var out: Array[int] = [0, 0, 0]
	for t in range(3):
		out[t] = (sets[t] as PackedFloat32Array).size() / 2
	return out


func _run() -> void:
	var seed: int = int(_world.seed)
	var cells: Array = (_scatter.get("_build_cells") as Array).duplicate()
	var totals_q: Array[int] = [0, 0, 0]
	var totals_l: Array[int] = [0, 0, 0]
	var sum_n0_q: int = 0
	var sum_n0_l: int = 0
	var tier_ok: int = 0
	var tier_bad: int = 0
	var ident_ok: int = 0
	var ident_bad: int = 0
	var nn_q: Array[float] = []
	var nn_l: Array[float] = []
	var nn_cells: int = 0
	for cell: Vector2i in cells:
		var tier: int = int(_scatter._tier_for(cell))
		if tier < 0:
			continue
		var pc_q: Dictionary = {}
		_scatter.set("quota_mode", true)
		_scatter._runtime_chunk_points(cell, 0, pc_q)
		var sets_q: Array = pc_q[cell]
		var pc_l: Dictionary = {}
		_scatter.set("quota_mode", false)
		_scatter._runtime_chunk_points(cell, 0, pc_l)
		var sets_l: Array = pc_l[cell]
		var cq: Array[int] = _tier_counts(sets_q)
		var cl: Array[int] = _tier_counts(sets_l)
		# 可见总量只统计每个 cell 的目标档（实际只有一个 tier 上屏）。
		totals_q[tier] += cq[tier]
		totals_l[tier] += cl[tier]
		var nq: int = cq[0]
		var nl: int = (sets_l[0] as PackedFloat32Array).size() / 2
		sum_n0_q += nq
		sum_n0_l += nl
		# stride 子集数量关系 + 位置逐字相同。
		if cq[1] == ceili(float(nq) / 8.0) and cq[2] == ceili(float(nq) / 32.0):
			tier_ok += 1
		else:
			tier_bad += 1
		var ok_ident: bool = true
		for t in range(1, 3):
			var step: int = [1, 8, 32][t]
			var a: PackedFloat32Array = sets_q[t]
			var b: PackedFloat32Array = sets_q[0]
			for k in range(a.size() / 2):
				var j: int = k * step
				if j * 2 + 1 >= b.size() or a[k * 2] != b[j * 2] or a[k * 2 + 1] != b[j * 2 + 1]:
					ok_ident = false
					break
			if not ok_ident:
				break
		if ok_ident:
			ident_ok += 1
		else:
			ident_bad += 1
		if nn_cells < NN_CELLS:
			nn_q.append_array(_nn_stats(sets_q[0]))
			nn_l.append_array(_nn_stats(sets_l[0]))
			nn_cells += 1

	var total_q: int = totals_q[0] + totals_q[1] + totals_q[2]
	var total_l: int = totals_l[0] + totals_l[1] + totals_l[2]
	print("STAGE3 cells=%d n0_q=%d n0_l=%d total_q=%d total_l=%d" % [
			cells.size(), sum_n0_q, sum_n0_l, total_q, total_l])
	print("STAGE3 quota_tiers=%s legacy_tiers=%s ratio=%.3f" % [
			str(totals_q), str(totals_l), float(total_q) / float(maxi(total_l, 1))])
	print("STAGE3 nn quota mean=%.3f p05=%.3f | legacy mean=%.3f p05=%.3f | cells=%d" % [
			_sum(nn_q) / maxf(float(nn_q.size()), 1.0), _pct(nn_q, 0.05),
			_sum(nn_l) / maxf(float(nn_l.size()), 1.0), _pct(nn_l, 0.05), nn_cells])
	# S2 重构后 legacy 路径仍按旧四档 stride(2/10/30) 统计，不能再与三档(1/8/32)逐档比总量；
	# 只锁 L0 单株密度不降，且 L1/L2 均有实例。
	_check(totals_q[0] >= int(float(totals_l[0]) * 0.98), "l0_density_not_lower",
			"quota L0 %d vs legacy %d" % [totals_q[0], totals_l[0]])
	_check(totals_q[1] > 0 and totals_q[2] > 0, "l1_l2_present",
			"quota L1=%d L2=%d" % [totals_q[1], totals_q[2]])
	_check(tier_bad == 0, "tier_stride_counts", "数量关系不符 %d/%d" % [tier_bad, tier_ok + tier_bad])
	_check(ident_bad == 0, "tier_identity", "位置子集不一致 %d/%d" % [ident_bad, ident_ok + ident_bad])
	var mq: float = _sum(nn_q) / maxf(float(nn_q.size()), 1.0)
	var ml: float = _sum(nn_l) / maxf(float(nn_l.size()), 1.0)
	_check(mq >= ml * 0.90 and mq <= ml * 1.15, "nn_mean_comparable",
			"quota %.3f legacy %.3f" % [mq, ml])
	_check(_pct(nn_q, 0.05) >= _pct(nn_l, 0.05) * 0.75, "nn_p05_no_clumping",
			"quota %.3f legacy %.3f" % [_pct(nn_q, 0.05), _pct(nn_l, 0.05)])


func _sum(a: Array[float]) -> float:
	var s: float = 0.0
	for v in a:
		s += v
	return s


func _finish() -> bool:
	print("STAGE3_VERIFY fail=", _fails, " []")
	quit()
	return true


func _process(_delta: float) -> bool:
	_frame += 1
	if _frame > 2400:
		_check(false, "timeout", "frame=%d" % _frame)
		return _finish()
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _frame == 1:
		_place()
	if not _settled():
		return false
	_run()
	return _finish()
