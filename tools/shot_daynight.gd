extends SceneTree
## 昼夜系统目视验收截图：day / dusk / night / 蓝调 / 深夜。
## Godot --headless --path . --script res://tools/shot_daynight.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/daynight"
const SkyLookModel = preload("res://scripts/SkyLookModel.gd")
const ToonStyle = preload("res://scripts/ToonStyle.gd")

var _main: Node
var _player
var _world
var f := 0
var _i := 0
var _done := false
var _shots: Array = [
	{"name": "01_day", "theme": "day"},
	{"name": "02_dusk", "theme": "dusk"},
	{"name": "03_night", "theme": "night"},
	{"name": "04_bluehour", "elev": -4.0},
	{"name": "05_deepnight", "elev": -30.0},
]

func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_player.set("_yaw", deg_to_rad(41.0))
	_player.set("_pitch", deg_to_rad(10.0))

func _apply_shot(s: Dictionary) -> void:
	if s.has("theme"):
		_main.call("_apply_theme", str(s["theme"]))
	else:
		var b: Dictionary = SkyLookModel.sample(float(s["elev"]),
				SkyLookModel.phase_for_elevation(float(s["elev"])))
		_main.call("_apply_look", b, true)

func _process(_delta: float) -> bool:
	if _done:
		return true
	f += 1
	# 第 2 帧：Main._ready 已完成，设置第一档
	if f == 2:
		_apply_shot(_shots[0])
	# 每档渲染 80 帧后截图并切下一档
	if f >= 2 and (f - 2) % 80 == 0:
		var idx: int = (f - 2) / 80
		if idx < _shots.size():
			var path: String = OUT + "/" + str(_shots[idx]["name"]) + ".png"
			var img: Image = root.get_viewport().get_texture().get_image()
			if img != null:
				img.save_png(path)
				print("SHOT ", path)
			else:
				printerr("SHOT NULL IMAGE ", path)
			if idx + 1 < _shots.size():
				_apply_shot(_shots[idx + 1])
			else:
				_done = true
				print("SHOTS DONE")
				quit(0)
	return false
