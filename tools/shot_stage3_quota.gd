extends SceneTree
## 阶段 3 同机位截图：解析配额 vs 旧逐点拒绝，平视 + 俯视，1:1 视口。
## 用法：Godot --path . --resolution 1280x720 --script res://tools/shot_stage3_quota.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/stage3_quota"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const HEADING: float = 0.4014257

var _main: Node
var _world
var _player
var _scatter
var _top: Camera3D
var _frame: int = 0
var _step: int = 0
var _wait: int = 0
var _pos: Vector3 = Vector3.ZERO
var _pending_path: String = ""
var _pending_cam: String = ""
var _shot_wait: int = 0


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)
	_player.set("_pitch", -0.10)


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _dirty_remaining() -> int:
	var n: int = 0
	var slots: Array = _scatter.get("_dirty_slots")
	var idx: Array = _scatter.get("_dirty_i")
	for t in range(slots.size()):
		n += maxi(0, (slots[t] as PackedInt32Array).size() - int(idx[t]))
	return n


func _settled() -> bool:
	if not _rings_ready() or _scatter == null or not is_instance_valid(_scatter):
		return false
	if bool(_world._decor_busy):
		return false
	if bool(_scatter.get("_busy")):
		return false
	if _dirty_remaining() > 0:
		return false
	return int(_scatter.get("_total")) > 0


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_pos = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)


func _shot(path: String) -> void:
	# 切相机后必须先强制画一帧，否则 get_image() 拿到的是上一台相机的画面。
	RenderingServer.force_draw()
	var img: Image = root.get_texture().get_image()
	if img != null:
		img.save_png(path)
		print("SHOT ", path)


func _camera_eye() -> void:
	var cam: Camera3D = _player.get_node_or_null("Camera3D")
	if cam == null:
		cam = root.get_camera_3d()
	if cam != null:
		cam.make_current()


func _camera_top() -> void:
	if _top == null or not is_instance_valid(_top):
		_top = Camera3D.new()
		_top.fov = 70.0
		_top.near = 0.1
		_top.far = 600.0
		root.add_child(_top)
	# 用玩家眼高做基准，避免环带未就绪时 ground_height 回退 0 把相机埋进地形。
	_top.global_position = Vector3(_pos.x, _pos.y + 120.0, _pos.z)
	_top.rotation_degrees = Vector3(-90.0, 0.0, 0.0)
	_top.make_current()


func _force_rebuild() -> void:
	if bool(_scatter.get("_busy")):
		return
	var focus: Vector3 = Vector3(_pos.x, _pos.y, _pos.z)
	var c: Vector2i = Vector2i(floori(_pos.x / float(_scatter.get("tile_size"))),
			floori(_pos.z / float(_scatter.get("tile_size"))))
	_scatter.call("_start_rebuild", c, focus)


func _request(path: String, cam: String) -> void:
	_pending_path = path
	_pending_cam = cam
	_shot_wait = 0


func _process(_delta: float) -> bool:
	_frame += 1
	if _frame > 3000:
		print("SHOT timeout")
		quit()
		return true
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _frame == 1:
		_place()
	# 切相机后至少隔一帧再抓图，否则 get_image() 还是上一台相机。
	if _pending_path != "":
		_shot_wait += 1
		if _shot_wait == 1:
			return false
		if _shot_wait == 2:
			if _pending_cam == "eye":
				_camera_eye()
			else:
				_camera_top()
			return false
		_shot(_pending_path)
		_pending_path = ""
		return false
	if _step == 0:
		if not _settled():
			return false
		_request(OUT + "/01_quota_eye.png", "eye")
		_step = 1
		return false
	if _step == 1:
		_request(OUT + "/02_quota_top.png", "top")
		_step = 2
		return false
	if _step == 2:
		_scatter.set("quota_mode", false)
		_scatter.call("_reset_cache")
		_force_rebuild()
		_step = 3
		_wait = 0
		return false
	if _step == 3:
		if _wait < 8:
			_wait += 1
			return false
		if not _settled():
			return false
		_request(OUT + "/03_legacy_eye.png", "eye")
		_step = 4
		return false
	if _step == 4:
		_request(OUT + "/04_legacy_top.png", "top")
		_step = 5
		return false
	if _step == 5:
		print("SHOT done")
		quit()
		return true
	return false
