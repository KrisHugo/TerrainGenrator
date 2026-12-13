extends SceneTree
## 任务 1 几何断言：无头运行，检查草叶 mesh 的全部硬性指标。
## 用法：Godot --headless --path . --script res://tools/verify_grass_blade.gd

const Blade := preload("res://scripts/GrassBladeMesh.gd")
const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_blade"

var _lines: Array[String] = []
var _fails: Array[String] = []


func _check(ok: bool, label: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + label + " : " + detail)
	if not ok:
		_fails.append(label)


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var mesh: ArrayMesh = Blade.build()
	var info: Dictionary = Blade.inspect(mesh)
	for k: String in info.keys():
		_lines.append("INFO %s = %s" % [k, str(info[k])])

	var aspect: float = float(info["aspect"])
	_check(aspect >= 8.5 and aspect <= 11.5, "aspect_1_10", "height/width=%.3f" % aspect)
	_check(int(info["vertices"]) == 18, "vertex_count", str(info["vertices"]))
	_check(int(info["triangles"]) == 14, "triangle_count", str(info["triangles"]))
	_check(int(info["segments"]) == 4, "segments", str(info["segments"]))
	_check(int(info["cross_blades"]) == 2, "cross_blades", str(info["cross_blades"]))
	_check(absf(float(info["color_r_root"])) < 0.001, "wind_mask_root", str(info["color_r_root"]))
	_check(absf(float(info["color_r_tip"]) - 1.0) < 0.001, "wind_mask_tip", str(info["color_r_tip"]))
	_check(absf(float(info["uv_y_root"])) < 0.001, "uv_y_root", str(info["uv_y_root"]))
	_check(absf(float(info["uv_y_tip"]) - 1.0) < 0.001, "uv_y_tip", str(info["uv_y_tip"]))
	var tip_n: Vector3 = info["tip_normal"]
	_check(tip_n.distance_to(Vector3.UP) < 0.001, "tip_normal_up", str(tip_n))
	_check(float(info["max_ring_normal_angle_deg"]) < 45.0, "smooth_normals",
		"max adjacent ring angle=%.2f deg" % float(info["max_ring_normal_angle_deg"]))
	_check(absf(float(info["height"]) - 1.2) < 0.001, "height_1_2m", str(info["height"]))
	_check(Blade.BEND_IN > 0.02 and Blade.BEND_OUT > 0.02, "curved_not_cone",
		"bend_in=%.3f bend_out=%.3f" % [Blade.BEND_IN, Blade.BEND_OUT])

	_lines.append("SUMMARY %d checks %d fail" % [_lines.size() - int(info.keys().size()) - 1, _fails.size()])
	for ln: String in _lines:
		print("BLADE ", ln)
	var fp: FileAccess = FileAccess.open(OUT + "/geometry_report.txt", FileAccess.WRITE)
	if fp != null:
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.close()
	print("BLADE VERIFY ", "OK" if _fails.is_empty() else ("FAILED: " + str(_fails)))
	quit(0 if _fails.is_empty() else 1)
