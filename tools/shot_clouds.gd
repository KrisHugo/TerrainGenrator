extends SceneTree
## 云系统目视验收截图：体积云（昼/仰视/暮/夜）+ 同一机位的片云版对照。
## 注意：体积云是 GPU raymarch，纯 --headless 下 get_texture() 返回 null，
## 必须用带窗口模式跑： godot --path . --script res://tools/shot_clouds.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/clouds"
const SkyLookModel = preload("res://scripts/SkyLookModel.gd")

var _main: Node
var _player
var f := 0
var _done := false
var _shots: Array = [
	{"name": "01_vol_day", "theme": "day", "pitch": 18.0, "mode": 1},
	{"name": "02_vol_day_up", "theme": "day", "pitch": 46.0, "mode": 1},
	{"name": "03_vol_dusk", "theme": "dusk", "pitch": 18.0, "mode": 1},
	{"name": "04_vol_night", "theme": "night", "pitch": 18.0, "mode": 1},
	{"name": "05_banks_day", "theme": "day", "pitch": 18.0, "mode": 3},
	{"name": "06_vol_low", "theme": "day", "pitch": 18.0, "mode": 2},
]

func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_player.set("_yaw", deg_to_rad(41.0))
	_player.set("_pitch", deg_to_rad(18.0))

func _apply_shot(s: Dictionary) -> void:
	_main.set("_cloud_mode", int(s["mode"]))
	_main.call("_apply_cloud_mode")
	_player.set("_yaw", deg_to_rad(41.0))
	_player.set("_pitch", deg_to_rad(float(s["pitch"])))
	var theme := str(s["theme"])
	_main.call("_apply_theme", theme)

func _process(_delta: float) -> bool:
	if _done:
		return true
	f += 1
	# 等世界把出生点附近的地形环都算完再取景，否则第一张只有空海。
	if f == 150:
		_apply_shot(_shots[0])
	if f >= 150 and (f - 150) % 70 == 0:
		var idx: int = (f - 150) / 70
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
