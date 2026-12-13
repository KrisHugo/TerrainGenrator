extends SceneTree
## 用真实地形函数生成 GrassScatter 输入：R8 密度图（白=密）+ R8 高度图。
## 用法：Godot --headless --path . --script res://tools/gen_grass_maps.gd

const OUT := "E:/GodotProjects/TerrainGenrator/assets"
const SIZE: int = 256           # 256 x 256 m
const SPAWN := Vector2(-94000.0, 170800.0)

var _main: Node
var _world
var f: int = 0
var _done: bool = false


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	print("MAPS ready, sampling ", SIZE, "x", SIZE, "m around ", str(SPAWN))


func _process(_delta: float) -> bool:
	if _done:
		return true
	f += 1
	if f < 320 or not _rings_ready():
		return false
	_done = true
	var raw_h: Array[float] = []
	var raw_d: Array[float] = []
	var hmin: float = 1e30
	var hmax: float = -1e30
	for j in range(SIZE):
		for i in range(SIZE):
			var wx: float = SPAWN.x + float(i) - float(SIZE) * 0.5
			var wz: float = SPAWN.y + float(j) - float(SIZE) * 0.5
			var h: float = _world.ground_height(wx, wz)
			if is_nan(h):
				h = _world.sea
			raw_h.append(h)
			hmin = minf(hmin, h)
			hmax = maxf(hmax, h)
			var hx: float = _world.ground_height(wx + 1.0, wz)
			var hz: float = _world.ground_height(wx, wz + 1.0)
			var slope: float = absf(hx - h) + absf(hz - h)
			var water_fade: float = clampf((h - _world.sea - 3.0) / 12.0, 0.0, 1.0)
			var slope_fade: float = 1.0 - clampf(slope / 14.0, 0.0, 1.0)
			raw_d.append(clampf(_world._grass_cover(wx, wz) * water_fade * slope_fade, 0.0, 1.0))
	var span: float = maxf(hmax - hmin, 0.001)
	var hb := PackedByteArray()
	var db := PackedByteArray()
	for k in range(raw_h.size()):
		hb.append(int(clampf((raw_h[k] - hmin) / span, 0.0, 1.0) * 255.0))
		db.append(int(clampf(raw_d[k], 0.0, 1.0) * 255.0))
	var himg: Image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_R8, hb)
	var dimg: Image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_R8, db)
	himg.save_png(OUT + "/height_map.png")
	dimg.save_png(OUT + "/density_map.png")
	var meta: FileAccess = FileAccess.open(OUT + "/grass_maps.txt", FileAccess.WRITE)
	if meta != null:
		meta.store_string("rect=%f,%f,%d,%d\nheight_min=%f\nheight_max=%f\nsea=%f\n" % [
			SPAWN.x - float(SIZE) * 0.5, SPAWN.y - float(SIZE) * 0.5, SIZE, SIZE, hmin, hmax, _world.sea])
		meta.close()
	var dsum: float = 0.0
	for d: float in raw_d:
		dsum += d
	print("MAPS DONE h=", hmin, "..", hmax, " mean density=", dsum / float(raw_d.size()))
	quit(0)
	return true
