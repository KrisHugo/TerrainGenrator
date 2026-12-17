extends Node3D
## 主场景：装配地形世界 + 第一人称角色 + 天空/云昼夜系统 + 调试 HUD。

const ToonStyle = preload("res://scripts/ToonStyle.gd")
const SkyLookModel = preload("res://scripts/SkyLookModel.gd")
const CloudField = preload("res://scripts/CloudField.gd")
const HighDensityGrass = preload("res://scripts/HighDensityGrass.gd")

@onready var world: TerrainWorld = $TerrainWorld
@onready var world_env: WorldEnvironment = $WorldEnvironment
@onready var sun: DirectionalLight3D = $Sun
@onready var player: FirstPersonController = $Player
@onready var high_grass: HighDensityGrass = $HighDensityGrass
@onready var hud: CanvasLayer = $HUD
@onready var info_label: Label = $HUD/Info
@onready var help_label: Label = $HUD/Help
@onready var status_label: Label = $HUD/Status

var _acc: float = 0.0
var _sky_mat: ShaderMaterial
var _outline_mat: ShaderMaterial
var _cloud: CloudField
var _theme_names: Array = []
var _theme_idx: int = 0
var _debug_view: int = 0
const DEBUG_LABELS: Array = ["正常", "LOD环着色", "法向", "色板索引", "斑驳密度", "密度/LOD层", "连片草地", "草皮底色", "坡度可走性"]

## 昼夜模式：false=静态三档，true=连续循环（仰角由相位驱动）。
var _daynight_cycle: bool = false
var _cycle_phase: float = 0.25   # 从正午开始
var _cycle_speed: float = 1.0 / 180.0  # 默认 3 分钟一昼夜；G 键调速度
const CYCLE_SPEEDS: Array = [1.0 / 480.0, 1.0 / 180.0, 1.0 / 60.0, 0.0]  # 8分/3分/1分/暂停
var _speed_idx: int = 1
var _time_acc: float = 0.0
## P8：昼夜循环里只有"重建色板纹理+重刷全环材质"需要节流（5Hz）；
## live bundle / 方向 uniform / 天空 / 灯光每帧同步，否则会退回静态档卡住。
var _palette_refresh_acc: float = 0.0
const PALETTE_REFRESH_PERIOD: float = 0.2

## 云档位：体积云（raymarch 步数）/ 片云（早期几何云，低配退回）。
## 体积云在 toon_sky 里跑，片云由 CloudField 提供；两者永不同屏。
const CLOUD_MODES: Array = [
	{"label": "体积云·高", "steps": 24.0},
	{"label": "体积云·中", "steps": 16.0},
	{"label": "体积云·低", "steps": 8.0},
	{"label": "片云", "steps": 0.0},
]
var _cloud_mode: int = 1


func _ready() -> void:
	# 只由 player.setup() 里的出生点落地流程触发首次 recentre，
	# 避免先用默认 center=(0,0) 提交一批、随后又跳到出生点再提交一批，
	# 造成旧批次结果与新 committed 中心不符、整批永远凑不齐。
	player.setup(world)
	# P6：高密度草海桥接。等首帧相机就位后再 setup，避免出生点相机还没生效。
	call_deferred("_setup_high_grass")
	world.rings_updated.connect(_on_rings_updated)
	world.theme_changed.connect(_on_theme_changed)
	_setup_sky()
	_setup_cloud()
	_apply_cloud_mode()
	_setup_outline()
	_theme_names = ToonStyle.theme_names()
	_theme_idx = maxi(_theme_names.find(world._theme), 0)
	_apply_theme(str(_theme_names[_theme_idx]))
	_refresh_hud()


func _process(delta: float) -> void:
	_acc += delta
	if _acc >= 0.2:
		_acc = 0.0
		_refresh_hud()
	_time_acc += delta

	# 昼夜循环：相位推进 → 仰角 → 一包参数同时驱动天空/云/光/地形色板。
	if _daynight_cycle and CYCLE_SPEEDS[_speed_idx] > 0.0:
		_cycle_phase = fmod(_cycle_phase + delta * CYCLE_SPEEDS[_speed_idx], 1.0)
		# P8：live bundle / 方向 uniform / 天空 / 灯光每帧同步（不再用 _acc==0.0
		# 让 4/5 帧退回静态档）；只有色板纹理+全环材质重建节流到 5Hz。
		var bundle: Dictionary = SkyLookModel.sample(
				SkyLookModel.elevation_for_phase(_cycle_phase), _cycle_phase)
		_palette_refresh_acc += delta
		var refresh_palette: bool = _palette_refresh_acc >= PALETTE_REFRESH_PERIOD
		if refresh_palette:
			_palette_refresh_acc = 0.0
		_apply_look(bundle, true, refresh_palette)

	var t: float = Time.get_ticks_msec() * 0.001
	if _sky_mat != null:
		_sky_mat.set_shader_parameter("sky_time", t)
		_sky_mat.set_shader_parameter("time", t)
		# 体积云在天空 shader 里按世界高度求交，需要相机世界坐标（天空没有相机矩阵）。
		var cam := get_viewport().get_camera_3d()
		if cam != null:
			_sky_mat.set_shader_parameter("cam_pos", cam.global_position)
	if _outline_mat != null:
		_outline_mat.set_shader_parameter("time", t)
	if _cloud != null:
		_cloud.update_params(t, Vector2(ToonStyle.WIND_DIR.x, ToonStyle.WIND_DIR.y),
				ToonStyle.WIND_STRENGTH)


func _setup_high_grass() -> void:
	if high_grass != null:
		high_grass.setup(world)


func _setup_outline() -> void:
	var shader: Shader = load("res://shaders/outline_screen.gdshader") as Shader
	_outline_mat = ShaderMaterial.new()
	_outline_mat.shader = shader
	ToonStyle.apply_params(_outline_mat)  # 集中线宽/墨色调参
	var rect: ColorRect = ColorRect.new()
	rect.name = "ScreenOutline"
	rect.set_anchors_preset(Control.PRESET_FULL_RECT)
	rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rect.material = _outline_mat
	hud.add_child(rect)
	hud.move_child(rect, 0)


func _setup_sky() -> void:
	var shader: Shader = load("res://shaders/toon_sky.gdshader") as Shader
	_sky_mat = ShaderMaterial.new()
	_sky_mat.shader = shader
	ToonStyle.apply_params(_sky_mat)
	# 体积云的风：与草地/水面共用同一份风向与强度。
	_sky_mat.set_shader_parameter("wind_dir",
			Vector2(ToonStyle.WIND_DIR.x, ToonStyle.WIND_DIR.y))
	_sky_mat.set_shader_parameter("wind_speed", ToonStyle.WIND_STRENGTH)
	var sky: Sky = Sky.new()
	sky.sky_material = _sky_mat
	# 天空每帧重灌（云在动），radiance 也按实时走，避免缓存的旧天空。
	sky.process_mode = Sky.PROCESS_MODE_REALTIME
	var env: Environment = world_env.environment
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	# 雾由地形/水面着色器按色带自己算，引擎物理雾和物理光照全部关掉。
	env.fog_enabled = false
	env.ambient_light_energy = 0.0


## 云档位切换：体积云只改天空的步数，片云则退回几何云（两者永不同屏）。
func _apply_cloud_mode() -> void:
	var steps: float = float(CLOUD_MODES[_cloud_mode]["steps"])
	if _sky_mat != null:
		_sky_mat.set_shader_parameter("cloud_on", 1.0 if steps > 0.0 else 0.0)
		_sky_mat.set_shader_parameter("cloud_steps", steps)
	if _cloud != null:
		_cloud.visible = steps <= 0.0
	_refresh_hud()


func _setup_cloud() -> void:
	var shader: Shader = load("res://shaders/toon_cloud_banks.gdshader") as Shader
	_cloud = CloudField.new()
	_cloud.name = "CloudField"
	_cloud.setup(shader)
	add_child(_cloud)


## 灌一包昼夜参数：天空、云、太阳灯、地形/水/装饰色板。
## live=true 表示循环中间态（无档名），色板走 ToonStyle.live_bundle。
## refresh_palette=false 时跳过色板纹理重建（循环里由 _palette_refresh_acc 控频）。
func _apply_look(bundle: Dictionary, live: bool, refresh_palette: bool = true) -> void:
	# ---- 天空 ----
	if _sky_mat != null:
		# 天空 uniform 名 ↔ SkyLookModel 包里的键（两套命名不完全一致，逐条对上）
		var sky_map: Dictionary = {
			"sky_top": "sky_top", "sky_mid": "sky_mid", "sky_low": "sky_low",
			"haze_color": "haze_color",
			"sun_color_v": "sun_color",
			"sun_dir": "sun_dir_visual",   # 天空里那颗发光体，不是光线方向
			"rim_dir": "rim_dir",          # 云的亮边方向：白天太阳、夜里月亮
			"moon_dir": "moon_dir", "moon_color": "moon_color", "moon": "moon",
			"stars": "stars", "star_rot": "star_rot",
			"horizon_curve": "horizon_curve", "bands": "bands", "band_soft": "band_soft",
			"halo": "halo", "haze": "haze", "haze_height": "haze_height",
			"cloud_light": "cloud_light", "cloud_shadow": "cloud_shadow",
			"cloud_haze": "cloud_haze", "cloud_rim": "cloud_rim",
			"cloud_rim_energy": "cloud_rim_energy",
		}
		for uni: String in sky_map:
			var src: String = sky_map[uni]
			if bundle.has(src):
				_sky_mat.set_shader_parameter(uni, bundle[src])
		_sky_mat.set_shader_parameter("sky_time", Time.get_ticks_msec() * 0.001)

	# ---- 云 ----
	if _cloud != null:
		_cloud.update_bundle(bundle)

	# ---- 太阳灯 / 月光：方向来自同一包，夜里自动变成月光 ----
	var d: Vector3 = bundle.get("light_dir", bundle.get("sun_dir", Vector3.DOWN))
	# S3：bundle 的 light_dir 是「指向太阳/月亮」的方向（与地形 sun_dir / 天空发光体同向）。
	# DirectionalLight3D 沿本地 -Z 发光，look_at 又把 -Z 对准目标 —— 因此目标要放在
	# 反向（-d），光才真正从太阳射向地面；原先 +d 把光源放到了地底下（真实阴影/受光全失效）。
	sun.look_at(sun.global_position - d, Vector3.UP)
	sun.light_color = bundle.get("sun_color", Color.WHITE)
	sun.light_energy = float(bundle.get("sun_energy", 1.0))

	# ---- 地形/水/装饰色板（live 时经 ToonStyle.live_bundle 注入）----
	if live:
		# 每帧：中间态包 + 轻量 uniform 同步（方向/雾色/水色，不重建材质）。
		ToonStyle.live_bundle = bundle
		world.apply_live_look(bundle)
		# 高密度草海的材质同样每帧跟随 sun_dir / 色板，否则夜里光向留白天档。
		if high_grass != null:
			high_grass.apply_theme(str(_theme_names[_theme_idx]))
		# 低频：色板纹理（6×3 插值色）+ 全环材质重刷，5Hz 肉眼无差。
		if refresh_palette:
			world.set_theme(str(_theme_names[_theme_idx]), true)
	else:
		ToonStyle.live_bundle = {}
		world.set_theme(str(_theme_names[_theme_idx]))


func _apply_theme(name: String) -> void:
	_daynight_cycle = false
	_theme_idx = maxi(_theme_names.find(name), 0)
	var anchor: Vector2 = SkyLookModel.anchors_for_theme(str(_theme_names[_theme_idx]))
	var bundle: Dictionary = SkyLookModel.sample(anchor.x, anchor.y)
	_apply_look(bundle, false)


func _on_theme_changed(_name: String) -> void:
	if high_grass != null:
		high_grass.apply_theme(str(_name))
	_refresh_hud()


## T 键：静态昼/暮/夜 → 连续循环 → 回到昼。
func _cycle_theme(delta: int) -> void:
	if _theme_names.is_empty():
		return
	if _daynight_cycle:
		_apply_theme("day")
		return
	var next: int = int(fmod(float(_theme_idx + delta + _theme_names.size() * 2),
			float(_theme_names.size())))
	if next == 0 and delta > 0 and _theme_idx == _theme_names.size() - 1:
		# 从 night 再按一次 T → 进入连续昼夜循环
		_daynight_cycle = true
		_cycle_phase = SkyLookModel.phase_for_elevation(SkyLookModel.NIGHT_ELEV)
		_palette_refresh_acc = 0.0
		_apply_look(SkyLookModel.sample(SkyLookModel.NIGHT_ELEV, _cycle_phase), true)
		return
	_apply_theme(str(_theme_names[next]))
	_refresh_hud()


func _on_rings_updated() -> void:
	_refresh_hud()


static func _fmt_count(v: float) -> String:
	if v >= 1000000.0:
		return "%.2fM" % (v / 1000000.0)
	if v >= 1000.0:
		return "%.1fK" % (v / 1000.0)
	return "%d" % int(v)


func _render_stats_text() -> String:
	# Performance 的渲染计数是上一帧聚合值；HUD 每 0.2s 刷新，避免数字跳得看不清。
	# RENDER_TOTAL_PRIMITIVES_IN_FRAME 在 Forward+ 下即本帧三角形/图元数。
	var fps: float = float(Performance.get_monitor(Performance.TIME_FPS))
	var fps_text: String = "%.1f FPS / %.1f ms" % [fps, 1000.0 / maxf(fps, 0.001)]
	if fps <= 0.01:
		fps_text = "采样中"
	var draws: float = float(Performance.get_monitor(
			Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	var tris: float = float(Performance.get_monitor(
			Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
	var objects: float = float(Performance.get_monitor(
			Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	var vram_mib: float = float(Performance.get_monitor(
			Performance.RENDER_VIDEO_MEM_USED)) / 1048576.0
	return "渲染: %s  |  Draw %s  |  三角面 %s  |  对象 %s  |  显存 %.1f MiB" % [
		fps_text, _fmt_count(draws), _fmt_count(tris), _fmt_count(objects), vram_mib,
	]


func _refresh_hud() -> void:
	if world == null or player == null:
		return
	var st: Dictionary = world.stats()
	var mode_text: String = "连续昼夜" if _daynight_cycle else "静态档"
	var speed_text: String = "暂停" if CYCLE_SPEEDS[_speed_idx] <= 0.0 else (
		"慢" if _speed_idx == 0 else ("中" if _speed_idx == 1 else "快"))
	info_label.text = "风格化地貌生成器  |  seed %d  |  预设 %s  |  水系 %s  LOD %s  |  高度档 %s  |  GPU %s  |  位移 %s\n%s  |  %s  |  循环速度 %s（G）  |  云 %s（V）" % [
		int(st["seed"]), str(st["preset"]),
		"开" if bool(st["hydro"]) else "关",
		"开" if bool(st["lod"]) else "关",
		str(st["lod_mode_name"]),
		"开" if bool(st["gpu"]) else "关",
		"开" if bool(st["displacement"]) else "关",
		mode_text, ToonStyle.label(world._theme), speed_text,
		str(CLOUD_MODES[_cloud_mode]["label"]),
	]
	var st2: Dictionary = world.stats()
	var hg: String = "关"
	if high_grass != null:
		var gst: Dictionary = high_grass.stats()
		if bool(gst.get("active", false)):
			var tiers: Array = gst.get("tiers", [0, 0, 0])
			hg = "开 %d 株 (T %d/%d/%d)" % [int(gst.get("total", 0)),
				int(tiers[0]), int(tiers[1]), int(tiers[2])]
		elif bool(gst.get("enabled", false)) and not bool(gst.get("inside_baked", false)):
			hg = "离开烘焙区·回退P5"
	status_label.text = (player.position_info()
		+ "\n环带(自动跟随): " + world.ring_status()
		+ "  采样复用 %d / 新算 %d" % [int(st2["reused"]), int(st2["computed"])]
		+ "\n高密度草海(K): " + hg
		+ "\n" + _render_stats_text())
	help_label.text = ("点击画面锁定鼠标 · WASD 移动 · 鼠标环视 · Shift 冲刺 · "
		+ "空格 跳跃 · F 飞行/降落 · C 下降 · [ / ] 地形挡位 · T 昼/暮/夜/循环 · "
		+ "G 循环速度 · V 云档位(体积云/片云) · K 高密度草海 · F2 调试视图(当前:%s) · Esc 释放鼠标　|　地形随角色实时异步生成" % str(DEBUG_LABELS[_debug_view]))


func _cycle_profile(delta: int) -> void:
	var ids: Array = TerrainLODProfile.ids()
	if ids.is_empty():
		return
	var cur: int = ids.find(world.profile_id)
	var next: int = int(fmod(float(cur + delta + ids.size() * 2), float(ids.size())))
	if world.apply_profile(str(ids[next])):
		player.call_deferred("_snap_to_ground")
		_refresh_hud()


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_BRACKETLEFT:
			_cycle_profile(-1)
		elif event.keycode == KEY_BRACKETRIGHT:
			_cycle_profile(1)
		elif event.keycode == KEY_T:
			_cycle_theme(1)
		elif event.keycode == KEY_G:
			_speed_idx = int(fmod(float(_speed_idx + 1), float(CYCLE_SPEEDS.size())))
			_refresh_hud()
		elif event.keycode == KEY_V:
			_cloud_mode = int(fmod(float(_cloud_mode + 1), float(CLOUD_MODES.size())))
			_apply_cloud_mode()
		elif event.keycode == KEY_K:
			if high_grass != null:
				high_grass.toggle()
			_refresh_hud()
		elif event.keycode == KEY_F2:
			_debug_view = int(fmod(float(_debug_view + 1), float(DEBUG_LABELS.size())))
			world.set_debug_view(_debug_view)
			_refresh_hud()
		elif event.keycode == KEY_1:
			world.configure(1, "default_v33", true, true)
		elif event.keycode == KEY_2:
			world.configure(20261208, "archipelago", true, true)
		elif event.keycode == KEY_3:
			world.configure(31415, "continental", false, true)
		elif event.keycode == KEY_4:
			world.configure(90210, "pangea", false, true)
		elif event.keycode == KEY_5:
			world.configure(777, "island_chain", true, true)
		elif event.keycode == KEY_6:
			world.configure(12345, "island_scattered", true, true)
		else:
			return
		player.call_deferred("_snap_to_ground")
		_refresh_hud()
