extends SceneTree
## P8 昼夜修复专项验收：
##   1. live bundle 不再污染三档锚点（Invalid color code 根因）
##   2. 循环中间态每帧保持 live，不再退回静态档
##   3. 地形/装饰/高密度草的 sun_dir 每帧跟随同一包光向
## 用法：Godot --path . --script res://tools/verify_p8_daynight.gd

const SkyLookModel = preload("res://scripts/SkyLookModel.gd")
const ToonStyle = preload("res://scripts/ToonStyle.gd")

var fail := 0
var _main: Node
var _frames := 0
var _live_empty_frames := 0
var _dir_mismatch := 0
const CHECK_FRAMES := 40


func _check(cond: bool, msg: String) -> void:
	if not cond:
		fail += 1
		printerr("FAIL: ", msg)
	else:
		print("ok: ", msg)


func _initialize() -> void:
	print("=== P8-1 live 锚点污染回归 ===")
	var night_bundle: Dictionary = SkyLookModel.sample(SkyLookModel.NIGHT_ELEV, 0.75)
	ToonStyle.live_bundle = night_bundle
	for name: String in ["day", "dusk", "night"]:
		var a: Vector2 = SkyLookModel.anchors_for_theme(name)
		var b: Dictionary = SkyLookModel.sample(a.x, a.y)
		var t: Dictionary = ToonStyle.THEMES[name]
		_check((b["sky_top"] as Color).is_equal_approx(t["sky_top"]),
			"%s anchor sky_top under live bundle" % name)
		_check((b["fog"] as Color).is_equal_approx(t["fog"]),
			"%s anchor fog under live bundle" % name)
		var pal_ok := true
		for row in (b["pal"] as Array):
			for c in row:
				if not (c is Color):
					pal_ok = false
		_check(pal_ok, "%s anchor pal rows stay Color" % name)

	var tex: ImageTexture = ToonStyle.palette_texture("day")
	var img: Image = tex.get_image()
	var expect: Color = (night_bundle["pal"] as Array)[1][1]
	var got: Color = img.get_pixel(1, 1)
	_check(got.is_equal_approx(expect),
		"live palette texel(grass,mid) = bundle color (no HTML reparse)")
	ToonStyle.live_bundle = {}

	print("=== P8-2 光向语义（纯函数）===")
	var noon: Dictionary = SkyLookModel.sample(58.0, 0.25)
	var night: Dictionary = SkyLookModel.sample(-22.0, 0.75)
	_check((noon["light_dir"] as Vector3).is_equal_approx(noon["sun_dir"]),
		"light_dir alias == sun_dir")
	_check((noon["sun_dir"] as Vector3).is_equal_approx(noon["sun_dir_visual"]),
		"noon light direction == visual sun")
	_check((night["sun_dir"] as Vector3).is_equal_approx(night["moon_dir"]),
		"night light direction == moon")
	# 暮光半圈扫动本身较快（-2°..-12° 仰角内转 180°），按 1/960 相位采样
	# 才是"逐帧"口径；这里抓的是零向量翻转那种单步跳变，不是正常扫动速度。
	var max_jump := 0.0
	var prev: Vector3 = SkyLookModel.sample(0.0, 0.0)["sun_dir"]
	for i in range(1, 961):
		var p := float(i) / 960.0
		var d: Vector3 = SkyLookModel.sample(SkyLookModel.elevation_for_phase(p), p)["sun_dir"]
		max_jump = maxf(max_jump, prev.distance_to(d))
		prev = d
	_check(max_jump < 0.20, "24h light direction per-frame step %.4f < 0.20" % max_jump)

	print("=== P8-3 主场景循环逐帧 ===")
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	# Main._ready() 会在首个 idle 帧执行并调 _apply_theme() 把 cycle 置 false，
	# 所以必须在帧 2 之后再开循环，不能在这里直接 set。


func _process(_delta: float) -> bool:
	if _main == null:
		return false
	_frames += 1
	if _frames == 2:
		_main.set("_daynight_cycle", true)
		_main.set("_speed_idx", 2)   # 1 分钟一昼夜
		_main.set("_cycle_phase", 0.25)
		return false
	if _frames < 3:
		return false

	if _frames == 3:
		_check(bool(_main.get("_daynight_cycle")), "cycle flag stays true after _ready")
	if ToonStyle.live_bundle.is_empty():
		_live_empty_frames += 1
	var world: Node = _main.get_node("TerrainWorld")
	var mat: ShaderMaterial = world.get("_terrain_mat") as ShaderMaterial
	if mat != null:
		var dv: Variant = mat.get_shader_parameter("sun_dir")
		var bd: Variant = ToonStyle.live_bundle.get("sun_dir", null)
		if dv is Vector3 and bd is Vector3 and not (bd as Vector3).is_equal_approx(dv as Vector3):
			_dir_mismatch += 1

	if _frames < CHECK_FRAMES + 2:
		return false

	_check(_live_empty_frames == 0,
		"live_bundle never cleared over %d frames (empty=%d)" % [CHECK_FRAMES, _live_empty_frames])
	_check(_dir_mismatch == 0,
		"terrain sun_dir follows live bundle every frame (mismatch=%d)" % _dir_mismatch)

	# 主动推两个相位：验证"只刷 uniform、不重建色板"的路径也能翻光向。
	var noon: Dictionary = SkyLookModel.sample(58.0, 0.25)
	_main.call("_apply_look", noon, true, false)
	var d_noon: Vector3 = mat.get_shader_parameter("sun_dir")
	var night: Dictionary = SkyLookModel.sample(-22.0, 0.75)
	_main.call("_apply_look", night, true, false)
	var d_night: Vector3 = mat.get_shader_parameter("sun_dir")
	_check(d_noon.distance_to(d_night) > 0.5,
		"light-only live update flips direction day→night (%.3f)" % d_noon.distance_to(d_night))

	# 高密度草海同样吃同一包光向（同一份 live bundle）。
	var hg: Node = _main.get_node("HighDensityGrass")
	var scatter: Object = hg.get("scatter") as Object
	if scatter != null and is_instance_valid(scatter):
		var mats: Array = scatter.get("_mats")
		if not mats.is_empty():
			var gm: ShaderMaterial = mats[0] as ShaderMaterial
			if gm != null:
				var gd: Variant = gm.get_shader_parameter("sun_dir")
				_check(gd is Vector3 and (gd as Vector3).is_equal_approx(d_night),
					"high-density grass sun_dir == live bundle")

	print("=== RESULT: %d failures ===" % fail)
	quit(1 if fail > 0 else 0)
	return false
