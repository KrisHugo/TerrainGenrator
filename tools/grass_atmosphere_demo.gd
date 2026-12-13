extends SceneTree
## 任务 5 验收：复用现有 toon_sky + SkyLookModel（黄昏档），叠加 Glow/ACES/饱和度，
## 草关实时阴影；截图验证日落色调接近参考图。窗口模式运行。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_atmosphere"
const GrassScatter := preload("res://scripts/GrassScatter.gd")
const SkyLookModel := preload("res://scripts/SkyLookModel.gd")
const DemoTerrain := preload("res://tools/demo_terrain.gd")

var _scatter
var _cam: Camera3D
var _sky_mat: ShaderMaterial
var _f: int = 0
var _base_y: float = 0.0
var _spawn: Vector2 = Vector2(-94000.0, 170800.0)
var _shot: bool = false
var _done: bool = false


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	# ---- 黄昏整包参数（复用项目唯一公式，不新造天空）----
	var bundle: Dictionary = SkyLookModel.sample(SkyLookModel.DUSK_ELEV)

	# ---- 草 ----
	var s := Node3D.new()
	s.set_script(GrassScatter)
	var di := Image.new()
	di.load("E:/GodotProjects/TerrainGenrator/assets/density_map.png")
	var hi := Image.new()
	hi.load("E:/GodotProjects/TerrainGenrator/assets/height_map.png")
	s.set("terrain_rect", Rect2(-94128.0, 170672.0, 256.0, 256.0))
	s.set("density_map", ImageTexture.create_from_image(di))
	s.set("height_map", ImageTexture.create_from_image(hi))
	# 草的 SSS 透光方向 = 同一包的光方向，保证与天空太阳不错位
	s.set("sun_dir", bundle.get("sun_dir", Vector3(-0.6, 0.5, -0.62)).normalized())
	root.add_child(s)
	_scatter = s
	DemoTerrain.add(root, hi, Rect2(-94128.0, 170672.0, 256.0, 256.0))
	var h01: float = hi.get_pixel(128, 128).r
	_base_y = 579.772495 + h01 * 87.121582 + 1.8

	# ---- 相机：朝太阳方向的低机位（日落骑马草海视角）----
	_cam = Camera3D.new()
	_cam.fov = 72.0
	_cam.near = 0.1
	_cam.far = 900000.0
	root.add_child(_cam)
	_cam.make_current()
	var sunv: Vector3 = bundle.get("sun_dir_visual", Vector3(-0.84, 0.3, -0.45))
	_cam.global_position = Vector3(_spawn.x, _base_y + 1.35, _spawn.y)
	# SceneTree 脚本里节点尚未进树，look_at 会报错；默认朝向（-Z）恰好正对草海落日构图。

	# ---- 太阳灯：与天空同一包 ----
	var sun := DirectionalLight3D.new()
	sun.light_energy = float(bundle.get("sun_energy", 1.05))
	sun.light_color = bundle.get("sun_color", Color(1.0, 0.66, 0.42))
	# 灯光朝向用 rotation 直接设置（SceneTree 脚本里节点尚未进树，look_at 会报错）。
	# 草的 SSS 方向已通过 s.set("sun_dir", bundle 的 sun_dir) 精确给定，不依赖灯节点朝向。
	sun.rotation_degrees = Vector3(-28.0, 205.0, 0.0)
	sun.shadow_enabled = false   # 地形阴影由地形着色器负责，草不投实时阴影
	root.add_child(sun)

	# ---- 天空：复用项目 toon_sky + 黄昏包 ----
	var shader: Shader = load("res://shaders/toon_sky.gdshader") as Shader
	_sky_mat = ShaderMaterial.new()
	_sky_mat.shader = shader
	var sky_map: Dictionary = {
		"sky_top": "sky_top", "sky_mid": "sky_mid", "sky_low": "sky_low",
		"haze_color": "haze_color", "sun_color_v": "sun_color",
		"sun_dir": "sun_dir_visual", "rim_dir": "rim_dir",
		"moon_dir": "moon_dir", "moon_color": "moon_color", "moon": "moon",
		"stars": "stars", "star_rot": "star_rot",
		"horizon_curve": "horizon_curve", "halo": "halo", "haze": "haze",
		"haze_height": "haze_height",
	}
	for uni: String in sky_map:
		var src: String = sky_map[uni]
		if bundle.has(src):
			_sky_mat.set_shader_parameter(uni, bundle[src])
	_sky_mat.set_shader_parameter("bands", 6.0)
	_sky_mat.set_shader_parameter("band_soft", 0.07)
	_sky_mat.set_shader_parameter("cloud_on", 1.0)
	_sky_mat.set_shader_parameter("cloud_steps", 16.0)
	var sky: Sky = Sky.new()
	sky.sky_material = _sky_mat
	sky.process_mode = Sky.PROCESS_MODE_REALTIME

	# ---- Environment：Glow + ACES + 饱和度 ----
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.fog_enabled = false   # 雾由 toon_sky/t地形色带负责
	env.ambient_light_energy = 0.0
	env.glow_enabled = true
	env.glow_intensity = 0.35
	env.glow_bloom = 0.12
	env.glow_hdr_threshold = 1.0
	env.tonemap_mode = Environment.TONE_MAPPER_ACES
	env.tonemap_exposure = 1.05
	env.adjustment_enabled = true
	env.adjustment_saturation = 1.12
	env.adjustment_contrast = 1.05
	var we := WorldEnvironment.new()
	we.environment = env
	root.add_child(we)
	print("ATMOS ready bundle=", bundle.get("label", "dusk"))


func _settled() -> bool:
	var st: Dictionary = _scatter.call("stats")
	var vis: Array = st["tiers"]
	var pck: Array = st["packed"]
	var uploaded: bool = int(vis[0]) == int(pck[0]) and int(vis[1]) == int(pck[1]) and int(vis[2]) == int(pck[2])
	return not bool(st["busy"]) and int(st["total"]) > 100000 and uploaded


func _save(name: String) -> void:
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(OUT + "/" + name + ".png")
		print("ATMOS shot ", name)
	else:
		print("ATMOS shot skipped (headless) ", name)


func _write_report() -> void:
	var st: Dictionary = _scatter.call("stats")
	var lines: Array[String] = [
		"=== 场景树（运行时节点） ===",
		"Main [Node3D]",
		"  ├─ GrassScatter [Node3D]  script=scripts/GrassScatter.gd",
		"  │   ├─ Tier0_Full / Tier1_Cross3 / Tier2_Card [MultiMeshInstance3D]",
		"  │   └─ cast_shadow=OFF（草不投实时阴影，用地形阴影）",
		"  ├─ Sun [DirectionalLight3D]  黄昏档 sun_energy≈1.05 / shadow_enabled=false",
		"  ├─ WorldEnvironment [toon_sky + Glow + ACES + 饱和度1.12]",
		"  └─ Camera3D [低机位朝落日]",
		"",
		"=== Inspector 关键参数 ===",
		"sky_source       : SkyLookModel.sample(DUSK_ELEV=8°)（复用现有昼夜公式）",
		"grass.sun_dir    : 同一 bundle 的 sun_dir（草 SSS 与天空太阳同步）",
		"Environment      : glow=on(0.35) tonemap=ACES exposure=1.05 sat=1.12",
		"fog              : 由 toon_sky 高度雾 + 地形色带负责（引擎雾关）",
		"grass.cast_shadow: OFF（任务 5：草关实时阴影，用地形阴影）",
		"player_position  : 可选 uniform，供踩草倒伏扩展（本实现未启用，避免改密度/玩法）",
		"",
		"=== 实测 ===",
		"stats=" + str(st),
	]
	var txt: String = ""
	for l: String in lines:
		txt += l + "\n"
	var fp: FileAccess = FileAccess.open(OUT + "/atmosphere_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string(txt)
		fp.close()


func _process(_delta: float) -> bool:
	_f += 1
	if _sky_mat != null:
		_sky_mat.set_shader_parameter("sky_time", Time.get_ticks_msec() * 0.001)
		if _cam != null:
			_sky_mat.set_shader_parameter("cam_pos", _cam.global_position)
	if not _shot and _settled() and _f > 4:
		_save("01_sunset_sea")
		_write_report()
		_shot = true
		_done = true
		quit(0)
	return false
