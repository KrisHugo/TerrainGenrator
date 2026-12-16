extends Node3D
## P6/P7 接入桥：把 GrassScatter 高密度草海接到主场景。
##
## P7 改动：不再依赖离线烘焙的 density/height/chunk（固定 256×256m、绑 seed=1）。
## 改为运行时模式：密度取 TerrainWorld.grass_cover_at()，高度取 ground_height()，
## 密度/高度格随相机中心热更新 → 无限地形全图可用，换 seed/预设自动跟随。
##
## 职责：
##  1. 创建 GrassScatter 并注入 world（运行时生成）。
##  2. 同步 ToonStyle 色板 / 风向 / 太阳方向到 grass_wind 着色器。
##  3. 密度场为空的区域自动让位给内置 P5 草层，避免两层叠加。
##  4. 提供开关、状态与统计，供 HUD / 回归工具读取。

const GrassScatterScript := preload("res://scripts/GrassScatter.gd")

@export var user_enabled: bool = true
@export var radius_m: float = 100.0

var world: TerrainWorld
var scatter: Node3D
var _active: bool = false


func setup(w: TerrainWorld) -> void:
	world = w
	scatter = Node3D.new()
	scatter.name = "GrassScatterHighDensity"
	scatter.set_script(GrassScatterScript)
	# 运行时模式参数：高度/密度由 world 提供，不再读离线贴图。
	scatter.set("radius", radius_m)
	scatter.set("tile_size", 8.0)
	scatter.set("lod_near", 15.0)  # L0 单株草 → L1 草簇卡
	scatter.set("lod_mid", 40.0)   # L1 草簇卡 → L2 低模草丛 patch
	scatter.set("lod_far", 100.0)  # L2 → 地形草地层（L3 100–300m，不再画草几何）
	scatter.set("worker_count", 4) # P9 并行生成 worker 数
	scatter.set("frustum_cull", true)
	scatter.set("use_l1_blade", true)
	scatter.set("preview_density", 1.0)
	add_child(scatter)
	# _ready 已在 add_child 时跑过；注入 world 切运行时模式并初始化网格。
	scatter.call("setup_runtime", w, radius_m)

	apply_theme(w._theme)
	_apply_state()


func apply_theme(theme_name: String) -> void:
	if scatter != null and is_instance_valid(scatter):
		scatter.call("apply_theme", theme_name)


func _apply_state() -> void:
	var want: bool = user_enabled and world != null
	if want == _active:
		return
	_active = want
	if world != null and is_instance_valid(world):
		world.set_external_grass(want)
	if scatter != null and is_instance_valid(scatter):
		scatter.call("set_active", want)


func _process(_delta: float) -> void:
	_apply_state()


func toggle() -> bool:
	user_enabled = not user_enabled
	_apply_state()
	return user_enabled


func stats() -> Dictionary:
	var out: Dictionary = {}
	if scatter != null and is_instance_valid(scatter):
		out = scatter.call("stats")
	out["enabled"] = user_enabled
	# 兼容回归工具：运行时全图可用，inside_baked 恒为 true。
	out["inside_baked"] = true
	out["runtime"] = true
	out["active"] = _active
	return out
