extends SceneTree
## 诊断：对比烘焙 height_map 还原高度与实时 ground_height()。
const OUT := "res://assets/height_map.png"
var _main: Node
var _world
var _f: int = 0
var _done: bool = false

func _initialize() -> void:
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")

func _process(_d: float) -> bool:
	if _done:
		return true
	_f += 1
	if _f < 8:
		return false
	var done: bool = true
	for r in _world._rings:
		if int(r["task"]) >= 0:
			done = false
	if not done:
		return false
	_done = true
	var hi := Image.new()
	hi.load(OUT)
	var base: float = 579.772495
	var scale: float = 87.121582
	for dx in [-96, -64, -32, 0, 32, 64, 96]:
		var wx: float = -94000.0 + float(dx)
		var wz: float = 170800.0
		var px: int = clampi(int((wx - (-94128.0)) / 256.0 * 255.0), 0, 255)
		var py: int = clampi(int((wz - 170672.0) / 256.0 * 255.0), 0, 255)
		var h01: float = hi.get_pixel(px, py).r
		var baked: float = base + h01 * scale
		var live: float = _world.ground_height(wx, wz)
		print("ALIGN dx=%d px=%d baked=%.2f live=%.2f diff=%.2f" % [dx, px, baked, live, baked - live])
	quit(0)
	return true
