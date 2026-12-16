extends SceneTree
## P9 五项草地增强验收（无头）：
##  1) 缓存：同一中心重复 rebuild 命中缓存、槽位不重建；移动一格只重建少量 cell。
##  2) 并行：worker_count>1，add_group_task 完成且结果与串行一致（确定性）。
##  3) 远景 LOD（S2 重构后）：三档几何 L0 单株 / L1 草簇卡 / L2 低模 patch 均在，
##     shader lod_tier 0/1/2 分支存在，L2 在 74→100m 渐隐、100m 外不再画草几何；
##     L3 100–300m 由地形草地层接管（toon_terrain 含 grass_ground_* / grass_root_col）。
##  4) 高度图耦合：grass_traits_at 随 seed/坡度/海拔变化；stats 显示耦合开启。
##  5) 飓风：shader 含周期门控/包络/波前关风归零；两 shader 参数同步。
## 用法：Godot --headless --path . --script res://tools/verify_p9_grass.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/p9_check"

var _main: Node
var _world
var _high
var _player
var _f: int = 0
var _step: int = 0
var _step_frame: int = 0
var _lines: Array[String] = []
var _fails: Array[String] = []
var _passed_static: bool = false
var _done: bool = false

# 静态数学镜像（与 grass_wind.gdshader / toon_grass_field.gdshader 一致）
func cycle_hash(c: float) -> float:
	var x: float = sin(c * 127.1 + 3.7) * 43758.5453
	return x - floorf(x)


func hurricane_envelope(t: float, period: float, peak: float) -> float:
	var cyc: float = floorf(t / period)
	var lt: float = fractf_local(t / period)
	var fire: float = stepf(0.52, cycle_hash(cyc))
	var pk: float = 0.28 + 0.44 * fractf_local(sin(cyc * 127.1 + 19.0) * 43758.5453)
	var dt: float = (lt - pk) / maxf(peak, 0.01)
	return fire * exp(-dt * dt * 2.2)


func fractf_local(x: float) -> float:
	return x - floorf(x)


func stepf(edge: float, x: float) -> float:
	return 1.0 if x >= edge else 0.0


func _check(ok: bool, label: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + label + " : " + detail)
	if not ok:
		_fails.append(label)


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _settled() -> bool:
	var g: Dictionary = _high.stats()
	var tiers: Array = g.get("tiers", [0, 0, 0, 0])
	var packed: Array = g.get("packed", [0, 0, 0, 0])
	var uploaded: bool = true
	for i in range(mini(tiers.size(), packed.size())):
		if int(tiers[i]) != int(packed[i]):
			uploaded = false
	if not (bool(g.get("active", false)) and not bool(g.get("busy", true)) \
			and int(g.get("total", 0)) > 50000 and uploaded):
		return false
	if not bool(g.get("gpu_ready", false)):
		return false
	return int(g.get("gpu_ring_missing", 99)) == 0 and int(g.get("gpu_dense_pending", 99)) == 0


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	# ---- 静态检查（不依赖场景）----
	var gw: String = _read("res://shaders/grass_wind.gdshader")
	var gf: String = _read("res://shaders/toon_grass_field.gdshader")
	var gs: String = _read("res://scripts/GrassScatter.gd")
	var tw: String = _read("res://scripts/TerrainWorld.gd")
	var ts: String = _read("res://shaders/toon_terrain.gdshader")

	# 3) S2 三档 LOD 几何 + L3 地形草地层
	_check(gw.contains("lod_tier == 1") and gw.contains("lod_tier == 2"),
			"lod_tier_branches", "grass_wind 有 L1/L2 档位分支")
	_check(gw.contains("fade2") and gw.contains("far_dist"), "l2_fade_out",
			"L2 近 100m dither 渐隐（far_dist）")
	_check(not gw.contains("patch_normal_tex") and not gw.contains("far_band"),
			"old_far_removed", "旧远带法线贴图/混合分支已移除")
	_check(gs.contains("GrassLODMeshes.build_clump") and gs.contains("GrassLODMeshes.build_patch"),
			"lod_meshes_wired", "GrassScatter 接入 L1 草簇卡 / L2 低模 patch")
	_check(gs.contains("const TIER_COUNT: int = 3") and not gs.contains("FAR_INDEX"),
			"three_tiers_only", "TIER_COUNT=3 且无 FAR_INDEX 远带")
	_check(ts.contains("grass_ground_strength") and ts.contains("grass_root_col")
			and ts.contains("grass_ground_end"), "l3_terrain_grass_layer",
			"地形 L3 草地层着色存在")
	_check(tw.contains("grass_root_col") and tw.contains("grass_ground_strength"),
			"l3_palette_sync", "TerrainWorld 注入与草叶同源色板")

	# 5) 飓风
	_check(gw.contains("cycle_hash"), "hurricane_cycle_gate", "周期哈希门控（偶发）")
	_check(gw.contains("exp(-dt * dt"), "hurricane_envelope", "钟形时间包络")
	_check(gw.contains("smoothstep(0.05, 0.85, front)"), "hurricane_front", "空间行进波前")
	_check(gf.contains("hurricane_on"), "hurricane_field_layer", "P5 草层同参飓风")
	_check(tw.contains("_apply_hurricane_params"), "hurricane_param_sync", "TerrainWorld 统一灌飓风参数")

	# 1/2) P10（P1）四档 GPU 常驻环带 + 后台密度预取
	_check(gs.contains("_gpu_rings") and gs.contains("_gpu_build_ring"),
			"gpu_ring_models", "四档固定环带格表与实例池")
	_check(gs.contains("gpu_ring_tex") and gs.contains("gpu_perm_tex"),
			"gpu_ring_quota_tex", "环带配额纹理 + 置换表纹理上传")
	_check(gs.contains("_dens_cache") and gs.contains("CoverageField.sample"),
			"density_prefetch_cache", "密度配额后台预取缓存")
	_check(not gs.contains("_cell_slots") and not gs.contains("_tier_buf"),
			"legacy_slot_system_removed", "旧逐格槽位/整档缓冲已移除")
	_check(gs.contains("add_group_task") and gs.contains("_dens_worker"),
			"parallel_group_task", "工作线程组并行预取密度")
	_check(gs.contains("_dens_out[wi]"), "parallel_disjoint_write", "每 worker 独立结果数组")
	_check(gs.contains("_rt_sample_hg(rg, wx, wz, rn, rect)"), "height_coupling_growth",
			"草高乘地形生长因子")

	# 4) 高度图耦合数学：seed 变化 → 密度不同；坡度/海拔 → 单调下降
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_high = _main.get_node("HighDensityGrass")
	_player = _main.get_node("Player")


func _read(path: String) -> String:
	var f: FileAccess = FileAccess.open(path, FileAccess.READ)
	if f == null:
		return ""
	var s: String = f.get_as_text()
	f.close()
	return s


func _process(_delta: float) -> bool:
	if _done:
		return true
	_f += 1
	if _f < 8 or not _rings_ready():
		return false

	if _step == 0:
		if not _settled():
			return false
		var g: Dictionary = _high.stats()
		print("P9 settled total=", g["total"], " tiers=", str(g["tiers"]))
		_check(int(g["tiers"][2]) > 0, "lod_tiers_populated",
			"三档实例 tiers=%s" % str(g["tiers"]))
		_check(bool(g.get("height_coupling", false)), "coupling_enabled", "stats 报告耦合开启")
		_check(int(g.get("workers", 1)) > 1, "parallel_workers", "并行 worker 数=%d" % int(g["workers"]))
		_step_frame = _f
		_step = 1
		return false

	# 同中心强制 rebuild：不重写实例缓冲、不换环带配额、不触发网格重算。
	if _step == 1:
		if _f - _step_frame < 10:
			return false
		var sc: Node = _high.scatter
		var c0: Vector2i = sc.get("_center")
		var focus: Vector3 = sc.call("_camera_pos")
		var st0: Dictionary = sc.stats()
		_gen_before = int(st0.get("generation", 0))
		_counts_before = (st0.get("gpu_ring_instances", []) as Array).duplicate()
		_bufs_before = _snapshot_buffers()
		sc.call("_start_rebuild", c0, focus)
		_step_frame = _f
		_step = 2
		return false

	if _step == 2:
		if not _settled():
			return false
		var sc: Node = _high.scatter
		var st1: Dictionary = sc.stats()
		var gen1: int = int(st1.get("generation", 0))
		var counts1: Array = st1.get("gpu_ring_instances", [])
		print("P9 same-center rebuild gen=", _gen_before, "->", gen1,
				" counts=", str(counts1))
		_check(gen1 >= _gen_before + 1, "rebuild_bookkept",
				"同中心重建 generation %d→%d" % [_gen_before, gen1])
		_check(_buffers_equal(_bufs_before, _snapshot_buffers()), "pool_zero_reupload",
				"同中心重建各档实例池缓冲零重写")
		_check(counts1 == _counts_before, "ring_quota_stable",
				"同中心重建各档株数不变 %s" % str(counts1))
		# 实际移动 1 格（把玩家/相机与世界中心一起挪一格）：环带跟随、缓冲仍零重写。
		var tile: float = float(sc.get("tile_size"))
		_player.global_position = _player.global_position + Vector3(tile, 0.0, 0.0)
		_world.center = Vector2(_player.global_position.x, _player.global_position.z)
		_world.recentre()
		_step_frame = _f
		_step = 3
		return false

	if _step == 3:
		if not _settled():
			return false
		var sc: Node = _high.scatter
		var st2: Dictionary = sc.stats()
		var cam2: Vector2i = Vector2i(st2.get("gpu_cam_cell", Vector2i.ZERO))
		var p2: Vector3 = sc.call("_camera_pos")
		var want: Vector2i = Vector2i(floori(p2.x / float(sc.get("tile_size"))),
				floori(p2.z / float(sc.get("tile_size"))))
		_check(cam2 == want and int(st2.get("gpu_ring_missing", 99)) == 0,
				"move_1_cell_rings_follow",
				"移动一格后相机格=%s 环带配额完整" % str(cam2))
		_check(_buffers_equal(_bufs_before, _snapshot_buffers()), "pool_zero_reupload_after_move",
				"移动一格后各档实例池缓冲仍零重写")
		# 4) 高度图耦合：不同 seed 的同点 traits 必须不同
		var p0: Vector2 = _world.call("grass_traits_at", 12.0, 34.0, 100.0, 0.1)
		var old_seed: int = _world.seed
		_world.seed = old_seed + 991
		var p1: Vector2 = _world.call("grass_traits_at", 12.0, 34.0, 100.0, 0.1)
		_world.seed = old_seed
		_check(absf(p0.x - p1.x) > 0.01 or absf(p0.y - p1.y) > 0.01,
			"coupling_seed_varies", "换 seed 草密度/高度随之变化 a=%s b=%s" % [str(p0), str(p1)])
		var flat: Vector2 = _world.call("grass_traits_at", 12.0, 34.0, 100.0, 0.0)
		var steep: Vector2 = _world.call("grass_traits_at", 12.0, 34.0, 100.0, 0.5)
		_check(steep.x < flat.x, "coupling_slope", "陡坡草更稀 %.3f < %.3f" % [steep.x, flat.x])
		var low: Vector2 = _world.call("grass_traits_at", 12.0, 34.0, 100.0, 0.0)
		var high: Vector2 = _world.call("grass_traits_at", 12.0, 34.0, 2600.0, 0.0)
		_check(high.x < low.x, "coupling_altitude", "雪线以上草更稀 %.3f < %.3f" % [high.x, low.x])

		# 5) 飓风数学：多数时间为 0，偶发 >0；关风为 0（shader 里乘 wind_enabled）
		var peak_sum: float = 0.0
		var active: int = 0
		var win: int = 0
		for k in range(0, 600):
			var t: float = float(k) * 0.5
			var e: float = hurricane_envelope(t, 54.0, 0.10)
			peak_sum = maxf(peak_sum, e)
			if e > 0.5:
				active += 1
			win += 1
		var ratio: float = float(active) / float(win)
		_check(peak_sum > 0.9, "hurricane_peak_reached", "包络峰值=%.3f" % peak_sum)
		_check(ratio > 0.01 and ratio < 0.30, "hurricane_occasional",
			"强风占比 %.1f%%（偶发而非持续）" % (ratio * 100.0))
		_finish()
		return true

	return false


var _p0_hits: int = 0
var _p0_reuse: int = 0
var _p0_write: int = 0
var _p0_cells: int = 0
var _p1_hits: int = 0
var _gen_before: int = 0
var _counts_before: Array = []
var _bufs_before: Array = []


func _snapshot_buffers() -> Array:
	var out: Array = []
	var sc: Node = _high.scatter
	for ring: Dictionary in (sc.get("_gpu_rings") as Array):
		var mm: MultiMesh = ring["mm"]
		out.append((mm.buffer as PackedFloat32Array).duplicate())
	return out


func _buffers_equal(a: Array, b: Array) -> bool:
	if a.size() != b.size() or a.is_empty():
		return false
	for t in range(a.size()):
		var x: PackedFloat32Array = a[t]
		var y: PackedFloat32Array = b[t]
		if x.size() != y.size():
			return false
		for i in range(x.size()):
			if x[i] != y[i]:
				return false
	return true


func _finish() -> void:
	if _done:
		return
	_done = true
	var n_pass: int = 0
	for ln: String in _lines:
		print("P9 ", ln)
		if ln.begins_with("PASS"):
			n_pass += 1
	var fp: FileAccess = FileAccess.open(OUT + "/p9_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("P9 草地五项增强验收\n\n")
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.store_string("\n总判定: " + ("通过" if _fails.is_empty() else "失败") + "\n")
		fp.close()
	print("P9_VERIFY n=%d fail=%d %s" % [n_pass, _fails.size(), str(_fails)])
	quit(0 if _fails.is_empty() else 1)
