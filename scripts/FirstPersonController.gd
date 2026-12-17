class_name FirstPersonController
extends CharacterBody3D
## 第一人称角色控制器：鼠标视角 + WASD + 冲刺 + 跳跃 + 飞行。
##
## 行走改为基于地形高度场（ring_height_at O(1) 双线性采样，与渲染地形同源）的
## 解析贴地运动，不再依赖 22.5m 粗三角碰撞面的 move_and_slide：
##  - 斜坡上按坡度分解位移：超过可走角度时沿等高线滑行/下山，不会顶在三角面接缝上卡死；
##  - 跳跃/下落与落地平滑，脚下高度直接取当前已提交环带的高度缓存；
##  - 飞行按分段步进并始终夹在地表/海面以上，高速俯冲也不会穿进地底；
##  - 采样失败（环带尚未就绪）时回退纯函数 ground_height。

@export var walk_speed: float = 14.0
@export var sprint_speed: float = 42.0
@export var fly_speed: float = 120.0
@export var jump_velocity: float = 16.0
@export var gravity: float = 42.0
@export var mouse_sensitivity: float = 0.0022
@export var eye_height: float = 1.75
@export var max_floor_angle_deg: float = 50.0
## 实际可攀爬上限：略高于可走提示阈值，超过后沿等高线滑行（不卡死）。
@export var max_climb_angle_deg: float = 62.0
@export var fly_clearance: float = 0.55

@onready var camera: Camera3D = $Camera3D

var world: TerrainWorld
var flying: bool = false
var mouse_captured: bool = false

var _yaw: float = 0.0
var _pitch: float = 0.0
var _last_ground: float = 0.0
var _snap_pending: bool = false
var _grounded: bool = false
var _slide_side: float = 1.0
# 地面坡度可走性反馈（HUD 用）：来自高度场梯度。
var _slope_deg: float = 0.0
var _walkable: bool = true


func _ready() -> void:
	Input.set_mouse_mode(Input.MOUSE_MODE_CAPTURED)
	mouse_captured = true
	floor_max_angle = deg_to_rad(max_floor_angle_deg)
	floor_snap_length = 0.0
	global_position = Vector3(-94000.0, 0.0, 170800.0)
	_yaw = deg_to_rad(41.0)
	_pitch = deg_to_rad(-5.0)
	_snap_pending = true
	_grounded = false


## 地表高度（含海面夹取）：优先用当前已提交环带的 O(1) 高度缓存（与渲染顶点同源），
## 未覆盖时回退纯函数。返回 (h, valid)。
func _surface_at(wx: float, wz: float) -> float:
	if world == null:
		return 0.0
	var h: float = world.ring_height_at(wx, wz)
	if is_nan(h) or is_inf(h):
		h = world.ground_height(wx, wz)
	return maxf(h, world.sea)


func _snap_to_ground() -> void:
	if world == null:
		return
	var wx: float = global_position.x
	var wz: float = global_position.z
	var surface: float = _surface_at(wx, wz)
	global_position.y = surface + 0.02
	_last_ground = surface
	velocity = Vector3.ZERO
	_grounded = true
	_snap_pending = false
	world.center = Vector2(wx, wz)
	world.recentre(true)
	_update_slope_here()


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
			velocity = Vector3.ZERO
			if flying:
				_grounded = false
			else:
				# 关闭飞行后自然受重力下落并落到地表，不再瞬间硬吸到地面。
				_grounded = false
		elif event.keycode == KEY_R and world != null:
			world.center = Vector2(global_position.x, global_position.z)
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
		_snap_to_ground()
	delta = clampf(delta, 0.0001, 0.1)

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

	if flying:
		_move_flying(delta, wish)
	else:
		_move_grounded(delta, wish)

	world.center = Vector2(global_position.x, global_position.z)
	world.recentre()

	rotation.y = _yaw
	camera.rotation.x = _pitch
	camera.position.y = eye_height


## 沿高度场行走：坡度超过可攀爬上限时剔除上坡分量并沿等高线滑行，绝不卡死。
func _move_grounded(delta: float, wish: Vector3) -> void:
	var speed: float = sprint_speed if Input.is_action_pressed("sprint") else walk_speed
	var pos: Vector3 = global_position
	var h_now: float = _surface_at(pos.x, pos.z)

	if _grounded:
		if Input.is_action_just_pressed("jump"):
			velocity = Vector3(wish.x * speed, jump_velocity, wish.z * speed)
			_grounded = false
			var ny: float = pos.y + velocity.y * delta
			pos.x += velocity.x * delta
			pos.z += velocity.z * delta
			var h_new: float = _surface_at(pos.x, pos.z)
			pos.y = maxf(ny, h_new)
			global_position = pos
			return
		var step_len: float = speed * delta
		var step := Vector2(wish.x, wish.z) * step_len
		if step.length_squared() > 1e-10:
			var p1: Vector2 = Vector2(pos.x, pos.z) + step
			var h1: float = _surface_at(p1.x, p1.y)
			var dist: float = step.length()
			var max_climb_tan: float = tan(deg_to_rad(max_climb_angle_deg))
			if dist > 1e-5 and (h1 - h_now) / dist > max_climb_tan:
				# 上坡过陡：只允许沿等高线方向移动（去掉沿梯度方向的分量）。
				var e: float = 1.0
				var gx: float = (_surface_at(pos.x + e, pos.z) - _surface_at(pos.x - e, pos.z)) / (2.0 * e)
				var gz: float = (_surface_at(pos.x, pos.z + e) - _surface_at(pos.x, pos.z - e)) / (2.0 * e)
				var g := Vector2(gx, gz)
				var g2: float = g.length_squared()
				if g2 > 1e-8:
					var uphill_dot: float = step.dot(g)
					if uphill_dot > 0.0:
						var contour: Vector2 = step - g * (uphill_dot / g2)
						# 正对陡坡没有切向分量时，固定选一侧沿等高线滑行。
						if contour.length() < step_len * 0.15:
							var perp: Vector2 = Vector2(-g.y, g.x) / sqrt(g2)
							var sgn: float = 1.0 if perp.dot(step) >= 0.0 else -1.0
							if absf(perp.dot(step)) < 1e-4:
								sgn = _slide_side
							contour = perp * (step_len * 0.72 * sgn)
						step = contour
			pos.x += step.x
			pos.z += step.y
			var h_prev: float = h_now
			h_now = _surface_at(pos.x, pos.z)
			if h_prev - h_now > 2.5:
				# 走出陡坎/悬崖：进入下落状态而不是瞬间贴到崖底。
				_last_ground = h_now
				global_position = Vector3(pos.x, h_prev, pos.z)
				velocity = Vector3(wish.x * speed, 0.0, wish.z * speed)
				_grounded = false
				return
		pos.y = h_now
		_last_ground = h_now
		global_position = pos
		velocity = Vector3(wish.x * speed, 0.0, wish.z * speed)
		_update_slope_here()
		return

	# 空中/下落状态：水平控制 + 重力，接触地表即落地。
	velocity.x = wish.x * speed
	velocity.z = wish.z * speed
	velocity.y -= gravity * delta
	velocity.y = maxf(velocity.y, -180.0)
	var nx: float = pos.x + velocity.x * delta
	var nz: float = pos.z + velocity.z * delta
	var ny: float = pos.y + velocity.y * delta
	var h_there: float = _surface_at(nx, nz)
	if ny <= h_there:
		ny = h_there
		velocity.y = 0.0
		_grounded = true
		_last_ground = h_there
	global_position = Vector3(nx, ny, nz)
	if _grounded:
		_update_slope_here()


## 飞行：按位移分段步进，每段都把脚底夹在地表/海面以上（含安全余量），
## 高速飞行/俯冲都不会穿过地形或海面。
func _move_flying(delta: float, wish: Vector3) -> void:
	var speed: float = fly_speed if Input.is_action_pressed("sprint") else walk_speed * 2.0
	var vertical: float = 0.0
	if Input.is_action_pressed("jump"):
		vertical += 1.0
	if Input.is_key_pressed(KEY_C):
		vertical -= 1.0
	var dir: Vector3 = wish * speed + Vector3.UP * vertical * speed
	var total: Vector3 = dir * delta
	var dist: float = total.length()
	var steps: int = int(ceil(dist / 2.0)) if dist > 0.001 else 1
	steps = clampi(steps, 1, 64)
	var step: Vector3 = total / float(steps)
	var pos: Vector3 = global_position
	for i in range(steps):
		pos += step
		var floor_h: float = _surface_at(pos.x, pos.z) + fly_clearance
		if pos.y < floor_h:
			pos.y = floor_h
			if step.y < 0.0:
				step.y = 0.0
				dir.y = maxf(dir.y, 0.0)
	global_position = pos
	velocity = dir
	_grounded = false
	_last_ground = _surface_at(pos.x, pos.z)
	_slope_deg = 0.0
	_walkable = true


## 脚下坡度/可走性：从高度场有限差分求梯度（O(1)，不依赖碰撞体是否就绪）。
func _update_slope_here() -> void:
	if world == null:
		return
	var wx: float = global_position.x
	var wz: float = global_position.z
	var e: float = 1.5
	var hx: float = (_surface_at(wx + e, wz) - _surface_at(wx - e, wz)) / (2.0 * e)
	var hz: float = (_surface_at(wx, wz + e) - _surface_at(wx, wz - e)) / (2.0 * e)
	var ny: float = 1.0 / sqrt(1.0 + hx * hx + hz * hz)
	_slope_deg = rad_to_deg(acos(clampf(ny, -1.0, 1.0)))
	_walkable = _slope_deg <= max_floor_angle_deg + 0.01


func position_info() -> String:
	if world == null:
		return ""
	var st: Dictionary = world.stats()
	var c: Vector2 = st["center_cell"]
	var slope_txt: String = ("坡度 %.0f° %s" % [_slope_deg, "可走" if _walkable else "过陡"]) if not flying else "飞行"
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
