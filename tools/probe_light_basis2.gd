extends SceneTree
## 诊断：look_at 后 DirectionalLight3D 的 -Z（引擎光照射方向）指向。
var _l: DirectionalLight3D
var _f := 0

func _initialize() -> void:
	_l = DirectionalLight3D.new()
	root.add_child(_l)
	_l.global_position = Vector3(10.0, 20.0, 30.0)
	_l.look_at(_l.global_position + Vector3(0.6, 0.8, 0.0), Vector3.UP)

func _process(_d: float) -> bool:
	_f += 1
	if _f >= 3:
		_l.force_update_transform()
		var fwd: Vector3 = -_l.global_transform.basis.z
		print("LIGHTBASIS -Z=", fwd, " target dir=(0.6,0.8,0) dot=", snappedf(fwd.dot(Vector3(0.6,0.8,0.0).normalized()), 0.01))
		quit()
	return false
