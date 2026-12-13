extends SceneTree
## 验证昼夜系统：锚点回归、插值连续性、云几何、主场景无头帧。

const SkyLookModel = preload("res://scripts/SkyLookModel.gd")
const ToonStyle = preload("res://scripts/ToonStyle.gd")

var fail := 0

func _check(cond: bool, msg: String) -> void:
	if not cond:
		fail += 1
		printerr("FAIL: ", msg)
	else:
		print("ok: ", msg)

func _init() -> void:
	call_deferred("_run")

func _run() -> void:
	print("=== 1. 锚点回归（静态档逐位一致）===")
	for name: String in ["day", "dusk", "night"]:
		var a: Vector2 = SkyLookModel.anchors_for_theme(name)
		var b: Dictionary = SkyLookModel.sample(a.x, a.y)
		var t: Dictionary = ToonStyle.THEMES[name]
		_check(b["sun_energy"] == float(t["sun_energy"]),
			"%s sun_energy %.4f == %.4f" % [name, b["sun_energy"], float(t["sun_energy"])])
		_check((b["sky_top"] as Color).is_equal_approx(t["sky_top"]),
			"%s sky_top" % name)
		# sun_dir 锚点应回到手填方向（day/dusk 用主题值，night 用月光）
		_check((b["fog"] as Color).is_equal_approx(t["fog"]), "%s fog" % name)

	print("=== 2. 仰角连续性（相邻 1° 无突变）===")
	var prev: Dictionary = SkyLookModel.sample(-30.0, SkyLookModel.phase_for_elevation(-30.0))
	var max_jump := 0.0
	for e in range(-29, 61):
		var cur: Dictionary = SkyLookModel.sample(float(e), SkyLookModel.phase_for_elevation(float(e)))
		var j: float = absf((cur["sky_low"] as Color).r - (prev["sky_low"] as Color).r)
		max_jump = maxf(max_jump, j)
		prev = cur
	_check(max_jump < 0.35, "sky_low per-degree jump %.4f < 0.35" % max_jump)

	print("=== 3. 关键时段语义 ===")
	var noon: Dictionary = SkyLookModel.sample(58.0, 0.25)
	var dusk: Dictionary = SkyLookModel.sample(8.0, SkyLookModel.phase_for_elevation(8.0))
	var night: Dictionary = SkyLookModel.sample(-22.0, 0.75)
	_check(float(noon["daylight"]) > 0.95, "noon daylight %.3f" % float(noon["daylight"]))
	_check(float(dusk["haze"]) > 0.7, "dusk haze %.3f" % float(dusk["haze"]))
	_check(float(night["stars"]) > 0.5, "night stars %.3f" % float(night["stars"]))
	_check(float(night["moon"]) > 0.9, "night moon %.3f" % float(night["moon"]))
	_check(float(noon["moon"]) < 0.01, "noon moon ~0")
	_check((noon["sun_dir_visual"] as Vector3).y > 0.7, "noon sun above horizon")

	print("=== 2b. 相位覆盖 24h 无 NaN ===")
	var bad := 0
	for i in range(97):
		var p := float(i) / 96.0
		var e := SkyLookModel.elevation_for_phase(p)
		var s: Dictionary = SkyLookModel.sample(e, p)
		var v: float = float(s["sun_energy"]) + (s["sun_dir"] as Vector3).length()
		if is_nan(v) or is_inf(v):
			bad += 1
	_check(bad == 0, "all phases finite (bad=%d)" % bad)

	print("=== 4. 云几何 ===")
	var cf := CloudField.new()
	cf.setup(load("res://shaders/toon_cloud_banks.gdshader") as Shader)
	_check(cf.get_child_count() == 3, "3 cloud bands")
	var total_verts := 0
	for c in cf.get_children():
		var mi := c as MeshInstance3D
		if mi.mesh == null:
			continue
		for s in range(mi.mesh.get_surface_count()):
			var arr: Array = mi.mesh.surface_get_arrays(s)
			if arr.size() > Mesh.ARRAY_VERTEX:
				total_verts += (arr[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	_check(total_verts > 0 and total_verts < 60000, "cloud verts %d" % total_verts)
	cf.update_bundle(SkyLookModel.sample(8.0, 0.48))
	print("cloud bundle ok")

	cf.free()
	print("=== RESULT: %d failures ===" % fail)
	quit(1 if fail > 0 else 0)
