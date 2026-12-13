extends Node3D
## 任务 1 正交验收场景：单株草 + 三种观察角度 + 三种 debug 视图。
## 场景树：GrassBladePreview / Blade, CameraOrtho, Sun, WorldEnvironment

const Blade := preload("res://scripts/GrassBladeMesh.gd")

@export var view: int = 0          # 0=正面 1=斜 45° 2=侧面
@export_range(0, 2) var debug_view: int = 0

@onready var blade: MeshInstance3D = $Blade
@onready var cam: Camera3D = $CameraOrtho


func _ready() -> void:
	blade.mesh = Blade.build()
	var mat: ShaderMaterial = blade.material_override as ShaderMaterial
	if mat != null:
		mat.set_shader_parameter("debug_view", debug_view)
	cam.size = 1.55
	apply_view(view)


func apply_view(v: int) -> void:
	var target: Vector3 = Vector3(0.0, 0.60, 0.0)
	match v:
		0:
			cam.look_at_from_position(Vector3(0.0, 0.60, 3.0), target, Vector3.UP)
		1:
			cam.look_at_from_position(Vector3(2.2, 1.35, 2.2), target, Vector3.UP)
		2:
			cam.look_at_from_position(Vector3(3.0, 0.60, 0.0), target, Vector3.UP)
		_:
			cam.look_at_from_position(Vector3(0.0, 0.60, 3.0), target, Vector3.UP)


func set_debug(v: int) -> void:
	debug_view = v
	var mat: ShaderMaterial = blade.material_override as ShaderMaterial
	if mat != null:
		mat.set_shader_parameter("debug_view", v)
