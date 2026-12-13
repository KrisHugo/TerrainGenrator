extends SceneTree
## 临时探针：观察 P7 装饰实例在 headless 下的上传时序。

var _main: Node
var _world: Node
var _f := 0


func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")


func _process(_delta: float) -> bool:
	_f += 1
	if _f % 30 == 0:
		var t: MultiMesh = _world._decor_mms["tree"]
		var r: MultiMesh = _world._decor_mms["rock"]
		print("DECOR t=%d busy=%s tree=%d rock=%d" % [
			_f, str(_world._decor_busy), t.visible_instance_count, r.visible_instance_count])
	if _f >= 300:
		quit()
		return true
	return false
