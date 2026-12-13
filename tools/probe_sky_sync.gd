extends SceneTree
## 临时诊断：确认 DirectionalLight3D.look_at 方向语义 + 昼夜相位/仰角一致性。
const SkyLookModel = preload("res://scripts/SkyLookModel.gd")

func _initialize() -> void:
	var l := DirectionalLight3D.new()
	root.add_child(l)
	var d := Vector3(0.0, 1.0, 0.0)  # 指向"太阳"
	l.look_at(l.global_position + d, Vector3.UP)
	print("LIGHT look_at(pos+UP): -Z=", (-l.global_transform.basis.z),
		" +Z=", l.global_transform.basis.z, " (光沿 -Z 发射)")
	l.free()

	for p in [0.0, 0.25, 0.5, 0.562, 0.75, 0.9]:
		var e: float = SkyLookModel.elevation_for_phase(p)
		var b: Dictionary = SkyLookModel.sample(e, p)
		var back: float = SkyLookModel.phase_for_elevation(e)
		print("PHASE p=%.3f elev=%6.1f back=%6.3f sunVis.y=%.3f moon.y=%.3f label=%s" % [
			p, e, back,
			(b["sun_dir_visual"] as Vector3).y,
			(b["moon_dir"] as Vector3).y,
			str(b["label"])])
	quit()
