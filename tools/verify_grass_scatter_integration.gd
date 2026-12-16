extends SceneTree
## P6 接入验收：加载真实 Main.tscn，验证 GrassScatter 高密度草海能被主场景驱动。
## 输出：开/关对照、昼/暮/夜三档、帧时统计、状态断言。
## 用法：Godot --path . --script res://tools/verify_grass_scatter_integration.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_scatter_integration"

var _main: Node
var _world
var _high
var _player
var _f: int = 0
var _step: int = 0
var _step_frame: int = 0
var _done: bool = false
var _frames: Array[float] = []
var _report: Array[String] = []
var _pass: bool = true


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_high = _main.get_node("HighDensityGrass")
	_player = _main.get_node("Player")


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _shot(name: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(OUT + "/" + name + ".png")
		print("SHOT ", name)


func _assert(cond: bool, msg: String) -> void:
	_report.append(("PASS " if cond else "FAIL ") + msg)
	if not cond:
		_pass = false


func _next_step() -> void:
	_step += 1
	_step_frame = _f


func _process(delta: float) -> bool:
	if _done:
		return true
	_f += 1
	if _f < 8 or not _rings_ready():
		return false

	# 高密度草海需要后台线程建场 + 预算式上传，等 total>0 且上传追平。
	var gst: Dictionary = _high.stats()
	var tiers: Array = gst.get("tiers", [0, 0, 0])
	var packed: Array = gst.get("packed", [0, 0, 0])
	var uploaded: bool = int(tiers[0]) == int(packed[0]) \
		and int(tiers[1]) == int(packed[1]) and int(tiers[2]) == int(packed[2])
	var settled: bool = bool(gst.get("active", false)) and not bool(gst.get("busy", true)) \
		and int(gst.get("total", 0)) > 40000 and uploaded

	if _step == 0:
		if settled:
			print("SETTLED total=", gst["total"], " tiers=", str(tiers))
			_assert(true, "高密度草海在出生点自动启用")
			_assert(int(gst["total"]) > 40000, "三档实例合计 > 4 万（S2 半径 100m 草海）")
			_assert(int(tiers[0]) > 0 and int(tiers[1]) > 0 and int(tiers[2]) > 0, "三层 LOD 均有实例（L0 单株/L1 草簇/L2 patch）")
			_assert(not bool(_world._grass_field_root.visible), "内置 P5 草层被抑制")
			_shot("01_on_day")
			_next_step()
		return false

	# 风摆两帧：相机静止，间隔 18 帧，差异只来自草叶风场。
	if _step == 1 and _f - _step_frame == 18:
		_shot("01b_wind_later")
		return false

	# 采样窗口（约 120 帧，排除截图尖峰）
	if _f - _step_frame < 120:
		if _f - _step_frame > 20:
			_frames.append(delta)
		return false
	if _step == 1:
		var dt: Array[float] = []
		for v in _frames:
			dt.append(v * 1000.0)
		dt.sort()
		var median: float = dt[dt.size() / 2]
		var p95: float = dt[mini(int(float(dt.size()) * 0.95), dt.size() - 1)]
		print("PERF high-density grass ON median=%.3fms (%.1ffps) p95=%.3fms (%.1ffps)" % [
			median, 1000.0 / maxf(median, 0.01), p95, 1000.0 / maxf(p95, 0.01)])
		_report.append("PERF median=%.3fms p95=%.3fms" % [median, p95])
		_frames.clear()
		# 关闭高密度草海 → 回退 P5
		_high.set("user_enabled", false)
		_high.call("_apply_state")
		_next_step()
		return false

	if _step == 2:
		if _f - _step_frame < 30:
			return false
		var g2: Dictionary = _high.stats()
		_assert(not bool(g2.get("active", false)), "K 关闭后高密度草海停用")
		_assert(bool(_world._grass_field_root.visible), "关闭后 P5 草层恢复")
		_shot("02_off_p5_day")
		# 再开回来，切黄昏
		_high.set("user_enabled", true)
		_high.call("_apply_state")
		_main.call("_apply_theme", "dusk")
		_next_step()
		return false

	if _step == 3:
		if _f - _step_frame < 40 or not settled:
			return false
		_shot("03_on_dusk")
		_main.call("_apply_theme", "night")
		_next_step()
		return false

	if _step == 4:
		if _f - _step_frame < 40 or not settled:
			return false
		_shot("04_on_night")
		# 验证主题真的灌进草 shader：取三层材质 root_color 比较昼/夜
		_main.call("_apply_theme", "day")
		var sc: Node = _high.scatter
		var mats: Array = sc.get("_mats")
		var day_root: Color = mats[0].get_shader_parameter("root_color")
		_main.call("_apply_theme", "night")
		var night_root: Color = mats[0].get_shader_parameter("root_color")
		var color_delta: float = absf(day_root.r - night_root.r) \
			+ absf(day_root.g - night_root.g) + absf(day_root.b - night_root.b)
		_assert(color_delta > 0.05, "昼夜切换同步草叶色板")
		_report.append("COLOR day=%s night=%s" % [str(day_root), str(night_root)])
		_finish()
		return true

	return false


func _finish() -> void:
	if _done:
		return
	_done = true
	var fp: FileAccess = FileAccess.open(OUT + "/integration_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("P6 GrassScatter 主场景接入验收\n\n")
		for line: String in _report:
			fp.store_string(line + "\n")
		fp.store_string("\n总判定: " + ("通过" if _pass else "失败") + "\n")
		fp.close()
	print("INTEGRATION ", "PASS" if _pass else "FAIL")
	quit(0 if _pass else 1)
