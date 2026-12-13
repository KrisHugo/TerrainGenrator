extends SceneTree
## P8 连续昼夜循环目视验收：在同一场景里逐个相位推进，确认不再卡在夜档。
## 用法：Godot --path . --script res://tools/shot_live_cycle_p8.gd --resolution 960x540

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/p8_check/live_cycle"
const ToonStyle = preload("res://scripts/ToonStyle.gd")

var _main: Node
var _f := 0
var _i := 0
var _settle := 0
var _done := false
var _phases: Array = [0.50, 0.56, 0.62, 0.68, 0.75, 0.84, 0.93, 0.99]


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	var player: Node = _main.get_node("Player")
	player.set("_yaw", deg_to_rad(41.0))
	player.set("_pitch", deg_to_rad(10.0))


func _process(_delta: float) -> bool:
	if _done:
		return true
	_f += 1
	# Main._ready() 在帧 1 执行并重置 cycle；帧 2 之后才开启。
	if _f == 5:
		_main.set("_daynight_cycle", true)
		_main.set("_speed_idx", 3)   # 暂停自动推进，用相位序列确定性地采样
		_main.set("_cycle_phase", _phases[0])
		_main.call("_apply_look", preload("res://scripts/SkyLookModel.gd").sample(
			preload("res://scripts/SkyLookModel.gd").elevation_for_phase(_phases[0]), _phases[0]), true)
		_settle = _f + 24
		return false
	if _f < _settle:
		return false

	var path: String = OUT + "/phase_%03d.png" % int(round(_phases[_i] * 100.0))
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(path)
	var b: Dictionary = ToonStyle.live_bundle
	print("LIVE_CYCLE phase=%.3f label=%s elev=%.1f sunDir=%s img=%s" % [
		_phases[_i], str(b.get("label", "?")), float(b.get("elevation", 0.0)),
		str(b.get("sun_dir", Vector3.ZERO)), path])

	_i += 1
	if _i >= _phases.size():
		_done = true
		print("LIVE_CYCLE DONE")
		quit(0)
		return true
	_main.set("_cycle_phase", _phases[_i])
	var sky = preload("res://scripts/SkyLookModel.gd")
	_main.call("_apply_look", sky.sample(sky.elevation_for_phase(_phases[_i]), _phases[_i]), true)
	_settle = _f + 24
	return false
