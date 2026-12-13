extends SceneTree
## 临时诊断：look_at 后 DirectionalLight3D 的 -Z（发光方向）到底指向哪。
func _initialize() -> void:
	for d: Vector3 in [Vector3(0.6, 0.8, 0.0), Vector3(-0.6, 0.5, -0.62), Vector3(0.42, 0.62, 0.66)]:
		var l := DirectionalLight3D.new()
		root.add_child(l)
		l.global_position = Vector3(10.0, 20.0, 30.0)
		l.look_at(l.global_position + d, Vector3.UP)
		var fwd: Vector3 = -l.global_transform.basis.z
		print("DIR d=", d, " -> -Z=", fwd,
			" dot(d,-Z)=", snappedf(d.normalized().dot(fwd), 0.001),
			" dot(d,+Z)=", snappedf(d.normalized().dot(l.global_transform.basis.z), 0.001))
		l.free()
	quit()
