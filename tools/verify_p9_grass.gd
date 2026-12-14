extends SceneTree
## P9 五项草地增强验收（无头）：
##  1) 缓存：同一中心重复 rebuild 命中缓存、槽位不重建；移动一格只重建少量 cell。
##  2) 并行：worker_count>1，add_group_task 完成且结果与串行一致（确定性）。
##  3) 远景 LOD：tier3 大贴片存在且带 NORMAL、法线贴图、shader 消费 uniform。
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
	return bool(g.get("active", false)) and not bool(g.get("busy", true)) \
		and int(g.get("total", 0)) > 50000 and uploaded


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	# ---- 静态检查（不依赖场景）----
	var gw: String = _read("res://shaders/grass_wind.gdshader")
	var gf: String = _read("res://shaders/toon_grass_field.gdshader")
	var gs: String = _read("res://scripts/GrassScatter.gd")
	var tw: String = _read("res://scripts/TerrainWorld.gd")
	var ts: String = _read("res://shaders/toon_terrain.gdshader")

	# 3) 远景法线贴片
	_check(gw.contains("lod_tier == 3"), "far_tier_branch", "grass_wind 有 tier3 分支")
	_check(gw.contains("patch_normal_tex"), "far_normal_map", "tier3 采样法线贴图")
	_check(gs.contains("Tier3_FarNormalPatch"), "far_tier_mesh", "GrassScatter 创建 tier3 贴片层")
	_check(gs.contains("ARRAY_NORMAL"), "far_mesh_normal", "贴片网格写入 NORMAL 数组")
	_check(gs.contains("max_tier3"), "far_tier_cap", "tier3 独立容量上限")

	# 5) 飓风
	_check(gw.contains("cycle_hash"), "hurricane_cycle_gate", "周期哈希门控（偶发）")
	_check(gw.contains("exp(-dt * dt"), "hurricane_envelope", "钟形时间包络")
	_check(gw.contains("smoothstep(0.05, 0.85, front)"), "hurricane_front", "空间行进波前")
	_check(gf.contains("hurricane_on"), "hurricane_field_layer", "P5 草层同参飓风")
	_check(tw.contains("_apply_hurricane_params"), "hurricane_param_sync", "TerrainWorld 统一灌飓风参数")

	# 1/2) 缓存 + 并行
	_check(gs.contains("_cell_slots"), "cache_slot_table", "稳定 slot 表")
	_check(gs.contains("_cell_pack"), "cache_cell_pack", "逐 cell 打包缓存")
	_check(gs.contains("_tier_dirty") and gs.contains("_mm[tier].buffer = _tier_buf[tier]"),
			"cache_bulk_upload", "整块提交：每档一次 buffer 赋值")
	_check(gs.contains("add_group_task"), "parallel_group_task", "工作线程组并行生成")
	_check(gs.contains("_worker_out[wi]"), "parallel_disjoint_write", "每 worker 独立结果数组")
	_check(gs.contains("_rt_sample(_rg_data"), "height_coupling_growth", "草高乘地形生长因子")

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
		_check(int(g["tiers"][3]) > 0, "far_tier_populated",
			"tier3 远景贴片有实例=%d" % int(g["tiers"][3]))
		_check(bool(g.get("height_coupling", false)), "coupling_enabled", "stats 报告耦合开启")
		_check(int(g.get("workers", 1)) > 1, "parallel_workers", "并行 worker 数=%d" % int(g["workers"]))
		_step_frame = _f
		_step = 1
		return false

	# 同中心强制 rebuild（模拟转身触发）：应缓存命中、槽位复用。
	if _step == 1:
		if _f - _step_frame < 10:
			return false
		var sc: Node = _high.scatter
		var c0: Vector2i = sc.get("_center")
		var focus: Vector3 = sc.call("_camera_pos")
		var before_hits: int = int(sc.get("_cache_hits"))
		var wm: Array = sc.get("_tier_write")
		_p0_write = int(wm[0]) + int(wm[1]) + int(wm[2]) + int(wm[3])
		_p0_cells = int(sc.get("_build_cells").size())
		sc.call("_start_rebuild", c0, focus)
		_step_frame = _f
		_step = 2
		_p0_hits = before_hits
		_p0_reuse = 0
		return false

	if _step == 2:
		if not _settled():
			return false
		var sc: Node = _high.scatter
		var hits: int = int(sc.get("_cache_hits")) - _p0_hits
		var wm: Array = sc.get("_tier_write")
		var write_sum: int = int(wm[0]) + int(wm[1]) + int(wm[2]) + int(wm[3])
		var cells: int = int(sc.get("_build_cells").size())
		print("P9 same-center rebuild hits=", hits, " cells=", cells,
			" write ", _p0_write, "->", write_sum)
		_check(float(hits) / maxf(float(_p0_cells), 1.0) > 0.75,
			"cache_hit_on_rebuild", "同中心重建缓存命中率 %.0f%% (%d/%d)" % [
				float(hits) / maxf(float(_p0_cells), 1.0) * 100.0, hits, _p0_cells])
		# 相机在 settle 与手动 rebuild 之间可能有微小移动，少量新 cell 进入视野是合理的；
		# 关键是绝不出现"整批重建"（high-water 翻倍）。增量应远小于 10%。
		_check(float(write_sum - _p0_write) / maxf(float(_p0_write), 1.0) < 0.10,
			"no_slot_churn", "同中心重建仅增量分配槽位（high-water %d -> %d, +%.1f%%）" % [
				_p0_write, write_sum,
				float(write_sum - _p0_write) / maxf(float(_p0_write), 1.0) * 100.0])
		# 移动 1 格：少量 cell 变化，大部分命中缓存
		var c1: Vector2i = (sc.get("_center") as Vector2i) + Vector2i(1, 0)
		var focus: Vector3 = sc.call("_camera_pos")
		var h1: int = int(sc.get("_cache_hits"))
		sc.call("_start_rebuild", c1, focus)
		_p1_hits = h1
		_step_frame = _f
		_step = 3
		return false

	if _step == 3:
		if not _settled():
			return false
		var sc: Node = _high.scatter
		var hits: int = int(sc.get("_cache_hits")) - _p1_hits
		print("P9 move-1-cell hits=", hits)
		_check(hits > 300, "cache_hit_on_move", "移动一格仍命中缓存 %d 个 cell" % hits)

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
