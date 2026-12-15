class_name FirstPersonController
extends CharacterBody3D
## 第一人称角色控制器：鼠标视角 + WASD + 冲刺 + 跳跃 + 飞行。
## 行走使用 CharacterBody3D 的 move_and_slide() 与地形三角面碰撞，
## 所以能沿真实山坡上行；纯函数 ground_height() 只作为水面 / 湖面 /
## 碰撞尚未生成时的兜底（不会把角色从真实斜坡上硬拽下来）。

@export var walk_speed: float = 14.0
@export var sprint_speed: float = 42.0
@export var fly_speed: float = 120.0
@export var jump_velocity: float = 16.0
@export var gravity: float = 42.0
@export var mouse_sensitivity: float = 0.0022
@export var eye_height: float = 1.75
@export var max_floor_angle_deg: float = 50.0  # 与 ToonStyle.SHADER_PARAMS["walkable_angle_deg"] 同源

@onready var camera: Camera3D = $Camera3D

var world: TerrainWorld
var flying: bool = false
var mouse_captured: bool = false

var _yaw: float = 0.0
var _pitch: float = 0.0
var _last_ground: float = 0.0
var _snap_pending: bool = false
# 地面坡度可走性反馈（HUD 用）：来自实际碰撞法线采样，不是解析高度。
var _slope_deg: float = 0.0
var _walkable: bool = true


func _ready() -> void:
	# body 原点在脚底，胶囊中心上移 0.9m（见 Main.tscn），
	# 相机在脚底上方 eye_height 处。
	Input.set_mouse_mode(Input.MOUSE_MODE_CAPTURED)
	mouse_captured = true
	floor_max_angle = deg_to_rad(max_floor_angle_deg)
	floor_snap_length = 1.2
	global_position = Vector3(-94000.0, 0.0, 170800.0)
	_yaw = deg_to_rad(41.0)
	_pitch = deg_to_rad(-5.0)
	_snap_pending = true


func _snap_to_ground() -> void:
	if world == null:
		return
	# 优先射线命中真实地形碰撞面：解析高度是连续函数，网格是离散采样，
	# 两者在陡坡上可差数米；用解析高度直接放人会造成"站在斜坡里"被卡住。
	var wx: float = global_position.x
	var wz: float = global_position.z
	var analytic: float = world.ground_height(wx, wz)
	var surface: float = NAN
	var space: PhysicsDirectSpaceState3D = get_world_3d().direct_space_state
	var q: PhysicsRayQueryParameters3D = PhysicsRayQueryParameters3D.create(
			Vector3(wx, analytic + 200.0, wz),
			Vector3(wx, analytic - 400.0, wz))
	q.exclude = [get_rid()]
	var hit: Dictionary = space.intersect_ray(q)
	if not hit.is_empty() and hit.has("collider"):
		var col: Object = hit["collider"]
		# 只接受地形 / 海面碰撞体，不接受其它动态物体
		if col is StaticBody3D:
			surface = float((hit["position"] as Vector3).y)
	if not is_nan(surface):
		global_position.y = surface + 0.05
		_last_ground = surface
	else:
		global_position.y = analytic + 0.05
		_last_ground = analytic
	velocity = Vector3.ZERO
	world.center = Vector2(wx, wz)
	world.recentre(true)


func setup(p_world: TerrainWorld) -> void:
	world = p_world
	call_deferred("_snap_to_ground")


func _input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT \
			and event.pressed and not mouse_captured:
		Input.set_mouse_mode(Input.MOUSE_MODE_CAPTURED)
		mouse_captured = true
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_F:
			flying = not flying
			if not flying:
				velocity.y = 0.0
				_snap_pending = true
		elif event.keycode == KEY_R and world != null:
			world.recentre(true)
		elif event.keycode == KEY_ESCAPE:
			Input.set_mouse_mode(Input.MOUSE_MODE_VISIBLE)
			mouse_captured = false
	if event is InputEventMouseMotion and mouse_captured:
		_yaw -= event.relative.x * mouse_sensitivity
		_pitch -= event.relative.y * mouse_sensitivity
		_pitch = clampf(_pitch, deg_to_rad(-85.0), deg_to_rad(85.0))


func _physics_process(delta: float) -> void:
	if world == null:
		return
	if _snap_pending:
		_snap_pending = false
		_snap_to_ground()

	var forward: Vector3 = -global_transform.basis.z
	forward.y = 0.0
	forward = forward.normalized()
	var right: Vector3 = global_transform.basis.x
	right.y = 0.0
	right = right.normalized()

	var input_vec: Vector2 = Input.get_vector("move_left", "move_right",
			"move_forward", "move_back")
	var wish: Vector3 = right * input_vec.x + forward * (-input_vec.y)
	if wish.length_squared() > 1.0:
		wish = wish.normalized()

	var speed: float = sprint_speed if Input.is_action_pressed("sprint") else walk_speed
	if flying:
		speed = fly_speed if Input.is_action_pressed("sprint") else walk_speed * 2.0
		var vertical: float = 0.0
		if Input.is_action_pressed("jump"):
			vertical += 1.0
		if Input.is_key_pressed(KEY_C):
			vertical -= 1.0
		velocity = wish * speed + Vector3.UP * vertical * speed
		move_and_slide()
	else:
		velocity.x = wish.x * speed
		velocity.z = wish.z * speed
		if is_on_floor() and Input.is_action_just_pressed("jump"):
			velocity.y = jump_velocity
		else:
			velocity.y -= gravity * delta
			velocity.y = maxf(velocity.y, -180.0)
		move_and_slide()

		# P7 斜坡抖动修复：解析高度 ground_height() 是连续函数，和离散网格碰撞面在
		# 陡坡上相差可达数米。原来每帧比较两者并瞬移 Y，侧立斜坡时两个高度反复
		# 交叉 → 相机剧烈上下抖。现在：
		#  · 有地面碰撞（is_on_floor）时，完全信任 move_and_slide 的碰撞结果；
		#  · 只有悬空且脚底严重陷进地形（>2m）时才用解析高度救援，且只纠一次；
		#  · HUD 坡度取碰撞法线，玩家能直接看到脚下的可走角度。
		# 解析高度 ground_height() 一次约 1.3ms：正常站在地面时不再每个物理帧调用，
		# 只有下落途中（velocity.y<=0 且离地）才查，保底行为不变。
		if not is_on_floor() and velocity.y <= 0.0:
			var ground: float = world.ground_height(global_position.x, global_position.z)
			if global_position.y < ground - 2.0:
				global_position.y = ground + 0.05
				velocity.y = 0.0
		_update_slope()

	world.center = Vector2(global_position.x, global_position.z)
	world.recentre()

	rotation.y = _yaw
	camera.rotation.x = _pitch
	camera.position.y = eye_height


## 脚下坡度：优先取真实碰撞法线，退化时用解析高度有限差分。
## 只在落地时更新：悬空/飞行没有可走性可言，原来在空中每个物理帧还跑
## 4 次 ground_height()（约 5ms/tick），直接把帧率拖垮。
func _update_slope() -> void:
	if not is_on_floor():
		return
	var n: Vector3 = Vector3.UP
	var floor_ok: bool = false
	var count: int = get_slide_collision_count()
	for i in range(count):
		var col: KinematicCollision3D = get_slide_collision(i)
		if col == null:
			continue
		var cn: Vector3 = col.get_normal()
		if cn.y > 0.1 and cn.y > n.y:
			n = cn.normalized()
			floor_ok = true
	if not floor_ok:
		var wx: float = global_position.x
		var wz: float = global_position.z
		var d: float = 2.0
		var hx: float = world.ground_height(wx + d, wz) - world.ground_height(wx - d, wz)
		var hz: float = world.ground_height(wx, wz + d) - world.ground_height(wx, wz - d)
		n = Vector3(-hx, 2.0 * d, -hz).normalized()
	_slope_deg = rad_to_deg(acos(clampf(n.y, -1.0, 1.0)))
	_walkable = floor_max_angle <= 0.0 or _slope_deg <= rad_to_deg(floor_max_angle)


func position_info() -> String:
	if world == null:
		return ""
	var st: Dictionary = world.stats()
	var c: Vector2 = st["center_cell"]
	var slope_txt: String = ("坡度 %.0f° %s" % [_slope_deg, "可走" if _walkable else "过陡"]) if not flying else "飞行"
	# 脚下地面高度只在 HUD 刷新（5Hz）时算：优先用已生成网格的 O(1) 高度缓存，
	# 不再每个物理帧解析求值。
	var g: float = world.ring_height_at(global_position.x, global_position.z)
	if is_nan(g):
		g = world.ground_height(global_position.x, global_position.z)
	else:
		g = maxf(g, world.sea)
	_last_ground = g
	return "位置 (%.0f, %.0f) m  格 (%.0f, %.0f)  地面 %.1f m  %s" % [
		global_position.x, global_position.z, c.x, c.y,
		_last_ground, slope_txt,
	]
