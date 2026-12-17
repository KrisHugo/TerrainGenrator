class_name TerrainWorld
extends Node3D
## 玩家中心的环形 LOD 地形世界。

const ToonStyle = preload("res://scripts/ToonStyle.gd")

## 与 sim_server.SCENE_LAYERS 一致：玩家永远处在各环带的中心，
## 移动超过阈值就在后台线程按玩家新坐标重采样该环带 —— 地形生成的
## 中心点始终是玩家角色。地形高度完全来自 v32 纯函数 H(seed,x,z)，
## 因此相邻环带、前后两次生成的接缝恒为 0。

signal rings_updated
signal theme_changed(name: String)

@export var seed: int = 1
@export var preset: String = "default_v33"
@export var use_hydro: bool = true
@export var use_lod: bool = true
@export var vertical_exaggeration: float = 1.0
## GPU 可用时用静态网格 + 高度纹理做顶点位移，省掉每帧重建 ArrayMesh。
## 关闭后回到原来的 CPU 顶点网格路径（碰撞逻辑两者一致）。
@export var use_gpu_displacement: bool = true
## 当前 LOD 挡位 id（标准/精细/省算，也可注册自定义挡位）。
@export var profile_id: String = "standard"
## 启动时从该 ConfigFile 加载自定义挡位（每个 section 一个挡位）。
@export var profile_config_path: String = "res://lod_profiles.cfg"

## 方形同心 LOD 环。边界按 Chebyshev 距离（max(|dx|,|dz|)）裁切，
## 且每环边界都是自身与相邻环 step 的整数倍 —— 相邻环的四边形因此
## 在边界上精确共边：无重叠、无空洞、无交叉面。
## 列：key, half_span(m), n, tier, r0(m), r1(m), hydro, shift(m)
## step = 2*half_span/(n-1)；r0/r1 必须是自身 step 的整数倍。
## 远环用更少顶点：极远处的完整 evaluate 高频项全是别名噪声，
## 降低 n 能把单次全环重算从 ~1.5s 压到 ~0.12s，使"统一中心 + 全环同步"可行。
## 整张环表由当前挡位生成。列：key, half_span(m), n, tier, r0(m), r1(m), hydro, shift(m)
## step = 2*half_span/(n-1)。换挡时环表与所有派生常量一起切换，保持几何/法线/水面一致。
var _profile: Dictionary = {}
var ring_defs_near: Array = []
var ring_defs_mid: Array = []
var ring_defs_high: Array = []

## 所有环共用同一个中心（吸附到 P0 步长）。只有同心，方形环的边界才能严格对齐。
## 关键：中心一旦变化，所有环必须同步更新到同一个中心，否则各环边界错开，
## 单侧露出"加载空带"（此前每环用各自 shift*0.5 阈值触发，正是空带根因）。
## 中心吸附格随挡位 P0 步长变化。后台任务通过 payload 携带自己的快照。
var center_snap: float = 22.5
## 诊断用：true 时每次整批切环打印各段耗时（默认关）。
var profile_apply: bool = false
var _pa_tex_us: int = 0
var _pa_col_us: int = 0
var _depth_task: int = -1
var _depth_result: Dictionary = {}

static func snapped_center(c: Vector2, snap: float) -> Vector2:
	return Vector2(roundf(c.x / snap) * snap,
			roundf(c.y / snap) * snap)

var kernel_p: Dictionary = {}
var sea: float = 0.0
var center: Vector2 = Vector2.ZERO  # 玩家世界坐标 (米)

var _rings: Array = []          # 每个元素: {node, center, def, task_id, result, version, cached}
var _results: Dictionary = {}   # ring index -> 后台线程产出的数据
var _result_lock: Mutex
var _generation: int = 0        # 每次统一换中心 +1；结果带代号，过期结果直接丢弃
var _center_committed: Vector2 = Vector2(NAN, NAN)  # 已提交生成的环带中心
var _pending_data: Dictionary = {}  # 暂存本批已完成结果，等整批就绪再统一应用
var _terrain_mat: ShaderMaterial       # CPU 网格路径的卡通材质
var _displace_shader: Shader           # GPU 位移路径的卡通着色器
var _toon_cpu_shader: Shader
var _palette_tex: ImageTexture
var _theme: String = "day"
var _water_shader: Shader
var _water_near_mat: ShaderMaterial
var _water_far_mat: ShaderMaterial
var _depth_tex: ImageTexture
var _depth_rings: Dictionary = {}
var _decor_root: Node3D
var _decor_mats: Dictionary = {}
var _decor_hull_mats: Dictionary = {}
var _decor_meshes: Dictionary = {}
var _decor_mms: Dictionary = {}      # kind -> 当前激活 MultiMesh（向后兼容工具读取）
var _decor_buffers: Dictionary = {}  # kind -> [buf0, buf1]：双缓冲（旧画面保留到新批次上传完再切换）
var _decor_active_buf: int = 0
var _decor_uploading: bool = false
var _decor_center_committed: Vector2 = Vector2(NAN, NAN)
var _decor_req_center: Vector2 = Vector2(NAN, NAN)
var _decor_sig: String = ""
var _decor_force_pending: bool = false
const DECOR_REBUILD_DIST: float = 45.0
var _last_cam_pos: Vector3 = Vector3.ZERO   # 供重建时写入装饰 shader 的距离淡出
var _last_decor_count: int = 0
## P7：装饰避让同步重建卡顿。后台线程采样/排布，主线程按预算上传实例。
var _decor_task: int = -1
var _decor_busy: bool = false
var _decor_version: int = 0
var _decor_applied_version: int = -1
var _decor_payload: Dictionary = {}
var _decor_lists: Dictionary = {}
var _decor_upload_i: Dictionary = {}
## P5 连片草地：高密度草丛分块，和稀疏草装饰平行存在。
var _grass_field_root: Node3D
var _grass_field_mat: ShaderMaterial
var _grass_field_mesh: ArrayMesh
var _last_grass_field_count: int = 0
# P1-2：草场按 chunk 世界锚定缓存，recentre 只增删改视窗内 chunk，不再全量 free/上传。
var _grass_field_chunks: Dictionary = {}       # key(Vector2i) -> MultiMeshInstance3D
var _grass_field_sig: String = ""              # seed|preset|vex|step，变化时才作废缓存
var _field_task: int = -1
var _field_result_lock: Mutex = Mutex.new()
var _field_result: Dictionary = {}             # key -> PackedFloat32Array（每实例 16 float）
var _field_upload: Array[Vector2i] = []        # 待上传（新增/变更）chunk 队列
var _field_pending_keys: Array[Vector2i] = []  # 后台任务在飞期间新进视窗的 chunk，下一轮补发
var _field_active_keys: Array[Vector2i] = []   # 当前在飞任务负责的 chunk，完成后入上传队列
var _field_version: int = 0
## P6：外部高密度草海（GrassScatter）接管近景时，抑制内置 P5 草丛 + 稀疏草装饰，
## 避免两层草叠加过密 / z-fighting。仅影响"长草"，不改地形、树、石头。
var external_grass_active: bool = false
var _debug_view: int = 0
var _sea_plane: MeshInstance3D
var _near_water: MeshInstance3D
var _sea_body: StaticBody3D
var _worker_semaphore: Semaphore
var _generation_count: int = 0
var _last_reused: int = 0    # 最近一次生成复用的顶点数
var _last_computed: int = 0  # 最近一次生成新算的顶点数

## 按相机离地高度自动降档：0=近景(7环) 1=中空(6环) 2=高空(5环)。
## 高度档切换只改环定义，不改地形函数 —— 同坐标高度/法线/颜色完全不变。
var lod_mode: int = 0
var _ring_epoch: int = 0  # 档位代号；后台任务带此代号，过期直接丢弃
var _retired_nodes: Array = []  # 换档时暂留的旧环，等新批次全部就绪再退场
var _pending_mode: int = -1  # 换档请求：等当前批次完全稳定后再执行，避免连续重建
var _force_recentre: bool = false  # 强制整批换中心（出生/R 键），等当前批次结束后执行

## 离地高度换档阈值随挡位几何缩放（带滞回），避免阈值附近反复重建整批环。
var alt_enter_mid: float = 1200.0
var alt_exit_mid: float = 700.0
var alt_enter_high: float = 4000.0
var alt_exit_high: float = 2800.0


func _ring_defs() -> Array:
	return [ring_defs_near, ring_defs_mid, ring_defs_high][lod_mode]

# 法线/坡度对所有环用同一梯度步长 GRAD_STEP，否则相邻环在共边处（高度相同）
# 法线却不同 → Lambert 明暗与 biome 颜色出现接缝。一致性由纯函数 + 统一步长
# + 统一量化键保证；每环自己的查询缓存随 payload 跨帧复用（见 cached_base）。
const MAX_WORKERS: int = 3
## 统一法线梯度步长 = 当前挡位最内环格距。所有环取相同的四个邻居高度。
var grad_step: float = 22.5
## 河网在最外 hydro 环外边界淡出，宽度随挡位缩放。用全局固定边界而非各环
## 自身 r1/step —— 否则相邻环在共边处 fade 不同，出现一条蓝色接缝。
var hydro_edge: float = 1440.0
var hydro_fade_width: float = 360.0
const BASE_CACHE_MAX: int = 120000
## 视觉海面相对 sea 的下沉量（岸线不与水面共面）。物理海面仍在 sea。
const SEA_DROP: float = 1.6
## 远海平面相对近景水面的额外下沉：近景 Gerstner 波谷最低到 -wave_amp(1.4m)，
## 两张面若同高，波谷会切到远平面上，在海上露出大块远海纯色多边形（看着像海里"凸起地形"）。
## 取 1.8m（波幅 + 0.4m 余量）：远平面恒在近景波谷之下，绝不会反穿近景水面。
const SEA_FAR_SINK: float = 1.8
## 水下顶点相对视觉海面(sea-SEA_DROP)的深度分离间隙。
## 关键：间隙不能再是全局常数——40m 常数会把近景浅滩也整体压下去，
## 岸线三角形变成 40m 水下断崖，沙滩/浅滩起伏完全看不见。
## 现在按【到环中心的 Chebyshev 距离】连续变化：
##   r <= SEA_GAP_R0 (1440m, L0 外边界) → 4.2m：必须大于 SEA_DROP+SEA_FAR_SINK(3.4m)+余量，
##       否则 h≈0⁻ 的浅滩地形顶点会高于远海平面或近景波谷，从水里"凸"出来成为蓝色多边形；
##   1440m → 5760m (L1) 平滑升到 40m；
##   r >= SEA_GAP_R1 → 40m，远环保持原先根治 z-fighting 的分离量。
## 由于间隙只依赖世界坐标（共享中心 + 共享函数），相邻环在共边上取值
## 完全相同，T-junction 吸附照常有效，接缝仍为 0。
const SEA_GAP_NEAR: float = 4.2
const SEA_GAP_FAR: float = 40.0
## 间隙过渡半径随挡位缩放：近景浅滩保留，远环分离。
var sea_gap_r0: float = 1440.0
var sea_gap_r1: float = 5760.0


static func sea_gap_at(wx: float, wz: float, cx: float, cz: float,
		r0: float, r1: float) -> float:
	var r: float = maxf(absf(wx - cx), absf(wz - cz))
	var t: float = clampf((r - r0) / (r1 - r0), 0.0, 1.0)
	t = t * t * (3.0 - 2.0 * t)
	return lerpf(SEA_GAP_NEAR, SEA_GAP_FAR, t)

## 太阳方向（世界空间，指向太阳；与 Main.tscn 的 Sun 保持一致）。
const SUN_DIR: Vector3 = Vector3(-0.56, 0.75, -0.35)


func _init() -> void:
	# 在构造期创建，确保工作线程拿到 Callable 时锁一定存在。
	_result_lock = Mutex.new()


func _ensure_lock() -> void:
	if _result_lock == null:
		_result_lock = Mutex.new()


func _ready() -> void:
	_result_lock = Mutex.new()
	_apply_config()
	# 先加载自定义挡位配置，再应用当前挡位（必须在生成环节点之前）。
	var cfg_err: String = TerrainLODProfile.load_file(profile_config_path)
	if not cfg_err.is_empty():
		push_warning(cfg_err)
	if not apply_profile(profile_id):
		push_warning("挡位 %s 无效，回退 standard" % profile_id)
		apply_profile("standard")
	# 主线程预编译计算着色器；失败会 push_warning 并自动回退 CPU。
	TerrainGPUBaker.initialize()
	_displace_shader = load("res://shaders/toon_terrain.gdshader") as Shader
	_toon_cpu_shader = load("res://shaders/toon_terrain_cpu.gdshader") as Shader
	_palette_tex = ToonStyle.palette_texture(_theme)
	_terrain_mat = ShaderMaterial.new()
	_terrain_mat.shader = _toon_cpu_shader
	_apply_palette_params(_terrain_mat)
	_water_shader = load("res://shaders/toon_water.gdshader") as Shader
	_depth_tex = _make_empty_depth_tex()
	_water_near_mat = _make_water_mat(true)
	_water_far_mat = _make_water_mat(false)
	_setup_decor()

	var defs: Array = _ring_defs()
	for i in range(defs.size()):
		var d: Array = defs[i]
		var node: MeshInstance3D = MeshInstance3D.new()
		node.name = "Ring_" + str(d[0])
		add_child(node)
		_rings.append({
			"node": node, "center": Vector2(NAN, NAN), "def": d,
			"task": -1, "result": null, "revision": 0,
			"pending": null,  # P1-1：{payload, job}，GPU job 取回前工作线程未启动
			"want": Vector2(NAN, NAN),  # 该环当前任务/网格的目标中心
			"cached": null,  # 上一次生成的 {cx, cz, heights, tvals, mvals, oceans, river_s, lakes}
			"cached_base": null,  # 上一次的法线基础高度查询缓存（跨帧复用邻居）
		})

	# 海面：跟随玩家的大平面。细分避免单张巨大三角形被远裁剪面裁出闪烁的边界。
	# 尺寸略大于相机 far(900000m)，刚好盖住可见视锥即可 —— 再大只会把深度精度
	# 浪费在看不到的地方，并在远处与远环巨三角 grazing 相交产生 z-fighting。
	_sea_plane = MeshInstance3D.new()
	_sea_plane.name = "SeaPlane"
	var pm: PlaneMesh = PlaneMesh.new()
	pm.size = Vector2(2000000.0, 2000000.0)
	pm.subdivide_width = 24
	pm.subdivide_depth = 24
	_sea_plane.mesh = pm
	_sea_plane.material_override = _water_far_mat
	_sea_plane.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	# 视觉海面压低 1.6m：拉开与地形岸线的深度差，配合 reverse_z 消除
	# 远距离飞行时海面与地面之间的 z-fighting；物理海面仍在 sea，可正常站立。
	_sea_plane.position = Vector3(center.x, sea - SEA_DROP - SEA_FAR_SINK, center.y)
	add_child(_sea_plane)

	# 近景水面：低密度网格承载 Gerstner 波与深度色带，
	# 远处的巨平面只做纯色海天一线，避免波长被 48km 的网格间距采样成噪声。
	_near_water = MeshInstance3D.new()
	_near_water.name = "ToonWaterNear"
	var npm: PlaneMesh = PlaneMesh.new()
	npm.size = Vector2(2880.0, 2880.0)
	npm.subdivide_width = 60
	npm.subdivide_depth = 60
	_near_water.mesh = npm
	_near_water.material_override = _water_near_mat
	_near_water.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_near_water.position = Vector3(center.x, sea - SEA_DROP, center.y)
	add_child(_near_water)

	# 海面物理：一整块薄盒，让角色可以站在水面上；地形网格在陆地上方，
	# 物理会自动取更高的碰撞面，因此不会把角色压到水下。
	_sea_body = StaticBody3D.new()
	_sea_body.name = "SeaCollision"
	var sea_cs: CollisionShape3D = CollisionShape3D.new()
	var sea_box: BoxShape3D = BoxShape3D.new()
	sea_box.size = Vector3(2400000.0, 2.0, 2400000.0)
	sea_cs.shape = sea_box
	_sea_body.add_child(sea_cs)
	_sea_body.position = Vector3(center.x, sea - 1.0, center.y)
	add_child(_sea_body)


## P1-1：作废所有尚未取回的 GPU job（换 seed / 换挡 / 场景销毁），释放 RID。
func _cancel_pending_jobs() -> void:
	for r: Dictionary in _rings:
		var pending: Variant = r.get("pending")
		if pending == null:
			continue
		var job: Variant = (pending as Dictionary).get("job")
		if job != null:
			TerrainGPUBaker.cancel_bake(job as Dictionary)
		r["pending"] = null


func _exit_tree() -> void:
	# 必须先把自己名下的后台任务收干净：节点 free 掉之后线程池里的任务还在跑，
	# 下一次调自身方法就会踩到已释放的脚本实例 —— 日志里那串
	# `Bad address index` / `Nonexistent function '_decor_density' in base
	# 'previously freed'` 就是退出时装饰线程还在算草地密度。
	_wait_owned_tasks()
	_cancel_pending_jobs()
	_retire_old_rings()
	# 本地 RenderingDevice 与 shader/pipeline 由世界持有，退出时释放。
	TerrainGPUBaker.shutdown()


## 等本节点提交的所有线程池任务结束。只等待「还没被 wait 过」的 id：
## 每个任务收尾时都会把自己那个字段置 -1，所以这里不会重复 wait。
func _wait_owned_tasks() -> void:
	if _depth_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_depth_task)
		_depth_task = -1
	if _decor_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_decor_task)
		_decor_task = -1
		_decor_busy = false
	if _field_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_field_task)
		_field_task = -1
	for r: Dictionary in _rings:
		var t: int = int(r.get("task", -1))
		if t >= 0:
			WorkerThreadPool.wait_for_task_completion(t)
			r["task"] = -1


const DEPTH_TEX_SIZE: int = 96
const DEPTH_HALF: float = 1440.0


func _make_empty_depth_tex() -> ImageTexture:
	var img: Image = Image.create(DEPTH_TEX_SIZE, DEPTH_TEX_SIZE, false, Image.FORMAT_RGBAF)
	img.fill(Color(0.5, 0.0, 0.0, 1.0))
	return ImageTexture.create_from_image(img)


func _make_water_mat(near: bool) -> ShaderMaterial:
	var mat: ShaderMaterial = ShaderMaterial.new()
	mat.shader = _water_shader
	ToonStyle.apply_params(mat)  # 集中数值调参（波幅/雾距）
	mat.set_shader_parameter("depth_tex", _depth_tex)
	mat.set_shader_parameter("near_patch", 1.0 if near else 0.0)
	mat.set_shader_parameter("use_depth", 1.0 if near else 0.0)
	mat.set_shader_parameter("wave_amp", float(ToonStyle.SHADER_PARAMS["wave_amp"]) if near else 0.0)
	mat.set_shader_parameter("depth_half", float(ToonStyle.SHADER_PARAMS["depth_half"]))
	mat.set_shader_parameter("sea_level", sea)
	_apply_water_theme(mat)
	return mat


func _apply_water_theme(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	var t: Dictionary = ToonStyle.theme(_theme)
	# 水体深度色带直接取主题调色板的 ocean 三阶（暗/中/亮）：与地形/草地/云/
	# 昼夜色板严格同源，黄昏自然呈暖橙紫、夜晚冷蓝，不再是一套孤立水色。
	var pal_deep: Color = ToonStyle.palette_color(_theme, 0, 0)
	var pal_mid: Color = ToonStyle.palette_color(_theme, 0, 1)
	var pal_shallow: Color = ToonStyle.palette_color(_theme, 0, 2)
	mat.set_shader_parameter("water_shallow", Vector3(pal_shallow.r, pal_shallow.g, pal_shallow.b))
	mat.set_shader_parameter("water_mid", Vector3(pal_mid.r, pal_mid.g, pal_mid.b))
	mat.set_shader_parameter("water_deep", Vector3(pal_deep.r, pal_deep.g, pal_deep.b))
	mat.set_shader_parameter("foam_col", t["foam"])
	mat.set_shader_parameter("glitter_col", t["glitter"])
	# 掠射角天空反射：中天与地平线霭色的混合，水色与天空/雾同色温。
	var sky_ref: Color = (t["sky_mid"] as Color).lerp(t["fog"] as Color, 0.25)
	mat.set_shader_parameter("sky_col", Vector3(sky_ref.r, sky_ref.g, sky_ref.b))
	# 统一受光链路：水面与地形/草/树石共用同色板、光向、雾色与雾距。
	mat.set_shader_parameter("palette_tex", _palette_tex)
	mat.set_shader_parameter("sun_dir", t["sun_dir"])
	ToonStyle.apply_fog(mat, _theme)


## 用 P0/P1 环的高度缓存烘焙 ±1440m 海底高度纹理，
## 代价只有 96×96 次数组插值，不重新跑地形函数。
func _rebuild_depth_texture() -> void:
	if is_nan(_center_committed.x) or _depth_rings.is_empty():
		return
	# 96×96 插值约 4ms，原本同步跑在主线程切环帧里；现在扔给工作线程，
	# 主线程只留一次 96×96 纹理上传（下一帧取回）。快照里的环是字典+packed 数组，
	# _apply_ring 每次都整条替换、不原地改写，所以 worker 读到的是稳定副本。
	if _depth_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_depth_task)
		_depth_task = -1
	var snap: Dictionary = {
		"cx": _center_committed.x, "cz": _center_committed.y,
		"half": float(ToonStyle.SHADER_PARAMS["depth_half"]),
		"rings": _depth_rings.duplicate(),
		"out": PackedFloat32Array(),
	}
	_depth_result = snap
	_depth_task = WorkerThreadPool.add_task(
			Callable(self, "_depth_build_task").bind(snap), true, "terrain_depth_tex")


func _depth_build_task(snap: Dictionary) -> void:
	snap["out"] = _depth_build(snap)


## 96×96 深度纹理像素（行主序 RGBAF 平铺浮点）：先把两环的列/行映射表预计算成
## packed 数组，内层只剩数组下标 + lerp。原来逐点调 _sample_ring_height
## （每次 for in [0,1] 分配数组 + 字典 get 带默认值）+ set_pixel 要 55ms。
static func _depth_build(snap: Dictionary) -> PackedFloat32Array:
	var n_px: int = DEPTH_TEX_SIZE
	var half: float = float(snap["half"])
	var cx: float = float(snap["cx"])
	var cz: float = float(snap["cz"])
	var rings: Dictionary = snap["rings"]
	var inv_span: float = 2.0 * half / float(n_px - 1)
	var wx_arr := PackedFloat32Array()
	wx_arr.resize(n_px)
	var wz_arr := PackedFloat32Array()
	wz_arr.resize(n_px)
	var coord := PackedFloat32Array()
	coord.resize(n_px)
	coord[0] = -half
	for i in range(1, n_px):
		var t: float = float(i) * inv_span - half
		coord[i] = t
		wx_arr[i] = cx + t
		wz_arr[i] = cz + t
	# 两环各自的采样表：列/行索引 + 权重 + 是否落在该环矩形内。
	var descs: Array = []
	for idx: int in [0, 1]:
		var src: Dictionary = rings.get(idx, {})
		if src.is_empty():
			descs.append(null)
			continue
		var rcx: float = float(src["cx"])
		var rcz: float = float(src["cz"])
		var rhalf: float = float(src["half"])
		var n: int = int(src["n"])
		var step_m: float = 2.0 * rhalf / float(n - 1)
		var inv_step: float = 1.0 / step_m
		var x0: float = rcx - rhalf
		var z0: float = rcz - rhalf
		var hx_i0 := PackedInt32Array()
		hx_i0.resize(n_px)
		var hx_tx := PackedFloat32Array()
		hx_tx.resize(n_px)
		var hx_ok := PackedByteArray()
		hx_ok.resize(n_px)
		var hz_j0 := PackedInt32Array()
		hz_j0.resize(n_px)
		var hz_tz := PackedFloat32Array()
		hz_tz.resize(n_px)
		var hz_ok := PackedByteArray()
		hz_ok.resize(n_px)
		for k in range(n_px):
			var cw: float = coord[k]
			if absf(cw - rcx) <= rhalf:
				var fx: float = (wx_arr[k] - x0) * inv_step
				var i0: int = clampi(int(floorf(fx)), 0, n - 2)
				hx_i0[k] = i0
				hx_tx[k] = clampf(fx - float(i0), 0.0, 1.0)
				hx_ok[k] = 1
			else:
				hx_ok[k] = 0
			if absf(cw - rcz) <= rhalf:
				var fz: float = (wz_arr[k] - z0) * inv_step
				var j0: int = clampi(int(floorf(fz)), 0, n - 2)
				hz_j0[k] = j0
				hz_tz[k] = clampf(fz - float(j0), 0.0, 1.0)
				hz_ok[k] = 1
			else:
				hz_ok[k] = 0
		descs.append({
			"n": n, "h": src["h"],
			"xi0": hx_i0, "xtx": hx_tx, "xok": hx_ok,
			"zj0": hz_j0, "ztz": hz_tz, "zok": hz_ok,
		})
	var d0: Variant = descs[0]
	var d1: Variant = descs[1]
	# 展开到局部变量：像素循环里只碰 packed 数组下标和标量，不再查字典。
	var has0: bool = d0 != null
	var has1: bool = d1 != null
	var n0: int = 0
	var hs0 := PackedFloat32Array()
	var xi0_0 := PackedInt32Array()
	var xtx0 := PackedFloat32Array()
	var xok0 := PackedByteArray()
	var zj0_0 := PackedInt32Array()
	var ztz0 := PackedFloat32Array()
	var zok0 := PackedByteArray()
	if has0:
		var a0: Dictionary = d0
		n0 = int(a0["n"])
		hs0 = a0["h"]
		xi0_0 = a0["xi0"]
		xtx0 = a0["xtx"]
		xok0 = a0["xok"]
		zj0_0 = a0["zj0"]
		ztz0 = a0["ztz"]
		zok0 = a0["zok"]
	var n1: int = 0
	var hs1 := PackedFloat32Array()
	var xi0_1 := PackedInt32Array()
	var xtx1 := PackedFloat32Array()
	var xok1 := PackedByteArray()
	var zj0_1 := PackedInt32Array()
	var ztz1 := PackedFloat32Array()
	var zok1 := PackedByteArray()
	if has1:
		var a1: Dictionary = d1
		n1 = int(a1["n"])
		hs1 = a1["h"]
		xi0_1 = a1["xi0"]
		xtx1 = a1["xtx"]
		xok1 = a1["xok"]
		zj0_1 = a1["zj0"]
		ztz1 = a1["ztz"]
		zok1 = a1["zok"]
	var out := PackedFloat32Array()
	out.resize(n_px * n_px * 4)
	var o: int = 0
	const INV_RANGE: float = 1.0 / 8192.0
	for j in range(n_px):
		var row_ok0: bool = has0 and zok0[j] != 0
		var row_ok1: bool = has1 and zok1[j] != 0
		var row0: int = 0
		var tz0: float = 0.0
		if row_ok0:
			row0 = zj0_0[j] * n0
			tz0 = ztz0[j]
		var row1: int = 0
		var tz1: float = 0.0
		if row_ok1:
			row1 = zj0_1[j] * n1
			tz1 = ztz1[j]
		for i in range(n_px):
			var h: float = NAN
			if row_ok0 and xok0[i] != 0:
				var i0: int = xi0_0[i]
				var tx: float = xtx0[i]
				var b0: int = row0 + i0
				var b1: int = b0 + n0
				h = lerpf(lerpf(hs0[b0], hs0[b0 + 1], tx), lerpf(hs0[b1], hs0[b1 + 1], tx), tz0)
			if is_nan(h) and row_ok1 and xok1[i] != 0:
				var i1: int = xi0_1[i]
				var tx_1: float = xtx1[i]
				var c0: int = row1 + i1
				var c1: int = c0 + n1
				h = lerpf(lerpf(hs1[c0], hs1[c0 + 1], tx_1), lerpf(hs1[c1], hs1[c1 + 1], tx_1), tz1)
			if is_nan(h):
				out[o] = 0.5
				out[o + 1] = 0.0
			else:
				out[o] = clampf((h + 4096.0) * INV_RANGE, 0.0, 1.0)
				out[o + 1] = 1.0
			out[o + 2] = 0.0
			out[o + 3] = 1.0
			o += 4
	return out


## 主线程取回算好的深度图并原地更新纹理（一帧 96×96 上传，开销可忽略）。
func _poll_depth_texture() -> void:
	if _depth_task < 0:
		return
	if not WorkerThreadPool.is_task_completed(_depth_task):
		return
	WorkerThreadPool.wait_for_task_completion(_depth_task)
	_depth_task = -1
	var out: Variant = _depth_result.get("out")
	_depth_result = {}
	if out == null or (out as PackedFloat32Array).is_empty():
		return
	var n_px: int = DEPTH_TEX_SIZE
	var img: Image = Image.create_from_data(n_px, n_px, false, Image.FORMAT_RGBAF,
			(out as PackedFloat32Array).to_byte_array())
	# P1-3：原地更新同一张纹理，避免重建 GPU 纹理对象并重绑 shader。
	if _depth_tex != null \
			and _depth_tex.get_width() == DEPTH_TEX_SIZE \
			and _depth_tex.get_height() == DEPTH_TEX_SIZE:
		_depth_tex.update(img)
	else:
		_depth_tex = ImageTexture.create_from_image(img)
		_water_near_mat.set_shader_parameter("depth_tex", _depth_tex)
		_water_far_mat.set_shader_parameter("depth_tex", _depth_tex)


## 供运行时草层调用：从已生成的 P0/P1 高度缓存双线性取高（O(1)，避免逐株跑解析地形函数）。
## 覆盖半径 = P1 半跨度（标准挡 1440m），近景草半径 104m 恒在范围内。
func ring_height_at(wx: float, wz: float) -> float:
	# 深度环存的是未乘垂直夸张的原始高度（与 toon_terrain shader 的 vex 位移一致），
	# 必须乘 vex 才等于 ground_height() 的世界 Y，否则草会被埋到地下。
	return _sample_height_from(_depth_rings, wx, wz) * vertical_exaggeration


## P10 P2：草海高度网格的首建前置条件——两环高度快照已应用。
## 环未就绪时 ring_height_at 全返回 NAN，草海会退回昂贵的解析高度，
## 所以 GrassScatter 把首轮网格排到本函数为 true 之后再启动（首建 ~0.2s）。
func grass_heights_ready() -> bool:
	var a: Dictionary = _depth_rings.get(0, {})
	var b: Dictionary = _depth_rings.get(1, {})
	return not a.is_empty() and not b.is_empty()


func _sample_ring_height(wx: float, wz: float) -> float:
	return _sample_height_from(_depth_rings, wx, wz)


## 工作线程版：从传入的高度环快照取高度，避免与主线程 _apply_ring 写 _depth_rings 竞争。
static func _sample_height_from(rings: Dictionary, wx: float, wz: float) -> float:
	for idx: int in [0, 1]:
		var src: Dictionary = rings.get(idx, {})
		if src.is_empty():
			continue
		var cx: float = float(src["cx"])
		var cz: float = float(src["cz"])
		var half: float = float(src["half"])
		if maxf(absf(wx - cx), absf(wz - cz)) > half:
			continue
		var n: int = int(src["n"])
		var step_m: float = 2.0 * half / float(n - 1)
		var fx: float = (wx - (cx - half)) / step_m
		var fz: float = (wz - (cz - half)) / step_m
		var i0: int = clampi(int(floor(fx)), 0, n - 2)
		var j0: int = clampi(int(floor(fz)), 0, n - 2)
		var tx: float = clampf(fx - float(i0), 0.0, 1.0)
		var tz: float = clampf(fz - float(j0), 0.0, 1.0)
		var hs: PackedFloat32Array = src["h"]
		var h00: float = float(hs[j0 * n + i0])
		var h10: float = float(hs[j0 * n + i0 + 1])
		var h01: float = float(hs[(j0 + 1) * n + i0])
		var h11: float = float(hs[(j0 + 1) * n + i0 + 1])
		return lerpf(lerpf(h00, h10, tx), lerpf(h01, h11, tx), tz)
	return NAN


func _setup_decor() -> void:
	_decor_root = Node3D.new()
	_decor_root.name = "Decorations"
	add_child(_decor_root)
	var sh: Shader = load("res://shaders/toon_decor.gdshader") as Shader
	var hsh: Shader = load("res://shaders/toon_decor_hull.gdshader") as Shader
	for kind: String in ["grass", "rock", "tree"]:
		var mat: ShaderMaterial = ShaderMaterial.new()
		mat.shader = sh
		_decor_mats[kind] = mat
		var hull: ShaderMaterial = ShaderMaterial.new()
		hull.shader = hsh
		hull.set_shader_parameter("thickness", 0.018 if kind == "grass" else 0.06)
		_decor_hull_mats[kind] = hull
	_decor_meshes["grass"] = _make_grass_mesh()
	# P7：树/石换成可辨识的低模几何。树=树干+两层锥冠（合并成一网格），
	# 石=不规则多面体块，不再是"圆锥+球"那种谁也认不出的剪影。
	_decor_meshes["tree"] = _make_tree_mesh()
	_decor_meshes["rock"] = _make_rock_mesh()
	# 持久双缓冲 MultiMesh：recentre/滑格时后台重排到备用缓冲，上传完一次性切换；
	# 旧缓冲在切换前保持可见，树石不再随移动/上传逐帧消失或闪烁。
	_decor_buffers.clear()
	_decor_active_buf = 0
	_decor_uploading = false
	for kind: String in ["grass", "rock", "tree"]:
		var caps: Dictionary = {"grass": 9000, "rock": 7000, "tree": 7000}
		var slots: Array = []
		for bi in range(2):
			var mm: MultiMesh = MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.use_custom_data = true
			mm.mesh = _decor_meshes[kind] as Mesh
			mm.instance_count = int(caps[kind])
			mm.visible_instance_count = 0
			var suffix: String = "" if bi == 0 else "_Alt"
			var mi: MultiMeshInstance3D = MultiMeshInstance3D.new()
			mi.name = kind.capitalize() + suffix
			mi.multimesh = mm
			mi.material_override = _decor_mats[kind] as Material
			# S3：树/石投真实方向光阴影（落到地形/草海），稀疏草不投影。
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if kind != "grass" \
					else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			_decor_root.add_child(mi)
			var hull: MultiMeshInstance3D = MultiMeshInstance3D.new()
			hull.name = kind.capitalize() + suffix + "Outline"
			hull.multimesh = mm
			hull.material_override = _decor_hull_mats[kind] as Material
			hull.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			_decor_root.add_child(hull)
			mi.visible = bi == 0
			hull.visible = bi == 0
			mi.set_meta("decor_buf", bi)
			hull.set_meta("decor_buf", bi)
			slots.append({"mm": mm, "body": mi, "hull": hull})
		_decor_buffers[kind] = slots
		_decor_mms[kind] = (slots[0] as Dictionary)["mm"]
	_setup_grass_field()
	_apply_decor_theme()


## 低模树：树干 + 两层交叠锥冠，顶点色 r 区分树干(0)/树冠(1) 供 shader 分色。
func _make_tree_mesh() -> ArrayMesh:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var cols := PackedColorArray()
	var sides: int = 6
	# 树干：细圆柱
	var trunk_h: float = 1.8
	var trunk_r: float = 0.20
	for s in range(sides):
		var a0: float = float(s) * TAU / float(sides)
		var a1: float = float(s + 1) * TAU / float(sides)
		var p0: Vector3 = Vector3(cos(a0) * trunk_r, 0.0, sin(a0) * trunk_r)
		var p1: Vector3 = Vector3(cos(a1) * trunk_r, 0.0, sin(a1) * trunk_r)
		var q0: Vector3 = Vector3(p0.x, trunk_h, p0.z)
		var q1: Vector3 = Vector3(p1.x, trunk_h, p1.z)
		var n: Vector3 = Vector3(cos((a0 + a1) * 0.5), 0.0, sin((a0 + a1) * 0.5))
		for tri: Array in [[p0, p1, q1], [p0, q1, q0]]:
			for v: Vector3 in tri:
				verts.append(v); norms.append(n); cols.append(Color(0, 0, 0, 1))
	# 两层锥冠：底半径/高度不同，错开叠出杉树剪影
	for layer in range(2):
		var base_y: float = 1.1 + float(layer) * 1.45
		var cone_h: float = 2.3 - float(layer) * 0.45
		var cone_r: float = 1.55 - float(layer) * 0.40
		var tip: Vector3 = Vector3(0.0, base_y + cone_h, 0.0)
		for s in range(sides):
			var a0: float = float(s) * TAU / float(sides) + 0.3
			var a1: float = float(s + 1) * TAU / float(sides) + 0.3
			var p0: Vector3 = Vector3(cos(a0) * cone_r, base_y, sin(a0) * cone_r)
			var p1: Vector3 = Vector3(cos(a1) * cone_r, base_y, sin(a1) * cone_r)
			var n: Vector3 = Vector3(cos((a0 + a1) * 0.5), 0.55, sin((a0 + a1) * 0.5)).normalized()
			for v: Vector3 in [p0, p1, tip]:
				verts.append(v); norms.append(n); cols.append(Color(1, 0, 0, 1))
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_COLOR] = cols
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## 低模石：不规则多面体（底面 6 边 + 顶面 5 边错峰 + 两顶点），法线逐面硬朗。
func _make_rock_mesh() -> ArrayMesh:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var cols := PackedColorArray()
	var nbot: int = 6
	var ntop: int = 5
	var bot: Array[Vector3] = []
	var top: Array[Vector3] = []
	for s in range(nbot):
		var a: float = float(s) * TAU / float(nbot)
		var r: float = 0.85 + 0.20 * sin(float(s) * 2.7)
		bot.append(Vector3(cos(a) * r, 0.0, sin(a) * r))
	for s in range(ntop):
		var a: float = float(s) * TAU / float(ntop) + 0.45
		var r: float = 0.62 + 0.24 * cos(float(s) * 1.9)
		top.append(Vector3(cos(a) * r, 0.95 + 0.18 * sin(float(s) * 2.1), sin(a) * r))
	var apex: Vector3 = Vector3(0.10, 1.42, -0.08)
	var base_c: Vector3 = Vector3(0.0, 0.0, 0.0)
	var add_face := func(v0: Vector3, v1: Vector3, v2: Vector3) -> void:
		var n: Vector3 = (v1 - v0).cross(v2 - v0).normalized()
		for v: Vector3 in [v0, v1, v2]:
			verts.append(v); norms.append(n); cols.append(Color(1, 0, 0, 1))
	for s in range(nbot):
		var s1: int = (s + 1) % nbot
		add_face.call(base_c, bot[s1], bot[s])
	for s in range(nbot):
		var s1: int = (s + 1) % nbot
		var t: int = int(round(float(s) / float(nbot) * float(ntop))) % ntop
		var t1: int = (t + 1) % ntop
		add_face.call(bot[s], bot[s1], top[t1])
		add_face.call(bot[s], top[t1], top[t])
	for s in range(ntop):
		var s1: int = (s + 1) % ntop
		add_face.call(top[s], top[s1], apex)
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_COLOR] = cols
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _make_grass_mesh() -> ArrayMesh:
	# A2 三层 LOD 的几何底座：3 片交叉叶，每片一个三角形。
	# 顶点色 r=片索引(0/1/2) 供 shader 按距离塌平，g=片内横向(-1/0/1) 供 alpha clip 渐细。
	var verts: PackedVector3Array = PackedVector3Array()
	var norms: PackedVector3Array = PackedVector3Array()
	var cols: PackedColorArray = PackedColorArray()
	for b in range(3):
		var a: float = float(b) * PI / 3.0
		var d: Vector3 = Vector3(cos(a), 0.0, sin(a))
		var side: Vector3 = Vector3(-d.z, 0.0, d.x) * 0.42
		var tip: Vector3 = d * 0.28 + Vector3(0.0, 1.40, 0.0)
		var n: Vector3 = side.cross(tip).normalized()
		verts.append(-side); verts.append(side); verts.append(tip)
		norms.append(n); norms.append(n); norms.append(n)
		cols.append(Color(float(b), -1.0, 0.0, 1.0))
		cols.append(Color(float(b), 1.0, 0.0, 1.0))
		cols.append(Color(float(b), 0.0, 1.0, 1.0))
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_COLOR] = cols
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _setup_grass_field() -> void:
	_grass_field_root = Node3D.new()
	_grass_field_root.name = "GrassField"
	add_child(_grass_field_root)
	var sh: Shader = load("res://shaders/toon_grass_field.gdshader") as Shader
	_grass_field_mat = ShaderMaterial.new()
	_grass_field_mat.shader = sh
	_grass_field_mesh = _make_grass_tuft_mesh()


## 每个实例不是"一株"，而是 6x6 叶片铺满一整格(约 2.4x2.4m)的草皮块，
## 相邻格互相交叠，才有连片草海而不是零星草丛。顶点色：
## r=叶片编号（按 blade_count 比例做 LOD），g=片内横向，b=叶片固定相位偏移，a=保留。
func _make_grass_tuft_mesh() -> ArrayMesh:
	var count: int = int(ToonStyle.SHADER_PARAMS.get("grass_field_blades", 20))
	var step_m: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_step", 2.4))
	var base_h: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_height", 0.88))
	var base_w: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_width", 0.13))
	var half: float = step_m * 0.58  # 略大于半格，保证邻块叶片交叠、没有 grass-free 缝隙
	var nx: int = 6
	var nz: int = int(ceil(float(count) / float(nx)))
	var verts: PackedVector3Array = PackedVector3Array()
	var norms: PackedVector3Array = PackedVector3Array()
	var cols: PackedColorArray = PackedColorArray()
	for b in range(count):
		var ci: int = b % nx
		var ri: int = b / nx
		var ux: float = (float(ci) + 0.5) / float(nx) * 2.0 - 1.0
		var uz: float = (float(ri) + 0.5) / float(nz) * 2.0 - 1.0
		# 固定抖动（只依赖叶片编号，不依赖实例），打散 5x4 的棋盘感。
		var jx: float = fmod(float(b * 17 % 11), 11.0) / 11.0 - 0.5
		var jz: float = fmod(float(b * 23 % 13), 13.0) / 13.0 - 0.5
		var base: Vector3 = Vector3((ux + jx * 0.22) * half, 0.0, (uz + jz * 0.22) * half)
		var a: float = fmod(float(b) * 2.3999632297 + 0.35, TAU)
		var d: Vector3 = Vector3(cos(a), 0.0, sin(a))
		var side_dir: Vector3 = Vector3(-d.z, 0.0, d.x)
		var width: float = base_w * (0.82 + 0.26 * fmod(float(b * 7 % 5), 5.0) / 4.0)
		var height: float = base_h * (0.72 + 0.28 * fmod(float(b * 5 % 7), 7.0) / 6.0)
		var tip: Vector3 = base + d * (width * 1.6) + Vector3(0.0, height, 0.0)
		var edge: Vector3 = side_dir * width
		var n: Vector3 = edge.cross(tip - base).normalized()
		if n.y < 0.0:
			n = -n
		verts.append(base - edge); verts.append(base + edge); verts.append(tip)
		norms.append(n); norms.append(n); norms.append(n)
		var phase: float = a / TAU
		cols.append(Color(float(b), -1.0, phase, 1.0))
		cols.append(Color(float(b), 1.0, phase, 1.0))
		cols.append(Color(float(b), 0.0, phase, 1.0))
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_COLOR] = cols
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _apply_decor_theme() -> void:
	var ids: Dictionary = {"grass": 1, "rock": 5, "tree": 2}
	var pal: Dictionary = ToonStyle.theme(_theme)
	var gc: Dictionary = ToonStyle.grass_colors(_theme)
	var g_root: Color = gc["root"]
	var g_tip: Color = gc["tip"]
	var g_dry: Color = gc["dry"]
	var g_sh: Color = gc["shadow"]
	var light_dir: Vector3 = pal.get("sun_dir", Vector3.DOWN)
	for kind: String in ids:
		var bi: int = int(ids[kind])
		var is_grass: bool = kind == "grass"
		var mat: ShaderMaterial = _decor_mats.get(kind) as ShaderMaterial
		if mat != null:
			ToonStyle.apply_params(mat)
			mat.set_shader_parameter("palette_tex", _palette_tex)
			mat.set_shader_parameter("biome_id", float(bi))
			# 兼容旧字段（树/石仍以调色板为准；草走统一草色组）
			mat.set_shader_parameter("lit_color", ToonStyle.palette_color(_theme, bi, 2))
			mat.set_shader_parameter("shadow_color", ToonStyle.palette_color(_theme, bi, 0))
			mat.set_shader_parameter("ao_color", ToonStyle.palette_color(_theme, bi, 0))
			mat.set_shader_parameter("root_color", Vector3(g_root.r, g_root.g, g_root.b))
			mat.set_shader_parameter("tip_color", Vector3(g_tip.r, g_tip.g, g_tip.b))
			mat.set_shader_parameter("dry_color", Vector3(g_dry.r, g_dry.g, g_dry.b))
			mat.set_shader_parameter("grass_shadow_pal", Vector3(g_sh.r, g_sh.g, g_sh.b))
			mat.set_shader_parameter("map_seed", seed)
			mat.set_shader_parameter("sun_dir", light_dir)
			mat.set_shader_parameter("sway", 0.16 * ToonStyle.WIND_STRENGTH if is_grass else 0.0)
			mat.set_shader_parameter("wind_dir", Vector2(ToonStyle.WIND_DIR.x, ToonStyle.WIND_DIR.y))
			mat.set_shader_parameter("is_grass", 1.0 if is_grass else 0.0)
			mat.set_shader_parameter("gust", float(ToonStyle.SHADER_PARAMS.get("grass_gust", 0.35)))
			mat.set_shader_parameter("fade_near", float(ToonStyle.SHADER_PARAMS["grass_fade_near"]))
			mat.set_shader_parameter("fade_mid", float(ToonStyle.SHADER_PARAMS["grass_fade_mid"]))
			mat.set_shader_parameter("fade_far", float(ToonStyle.SHADER_PARAMS["grass_fade_far"]))
			mat.set_shader_parameter("alpha_edge", float(ToonStyle.SHADER_PARAMS["grass_alpha_edge"]))
			ToonStyle.apply_fog(mat, _theme)
			mat.set_shader_parameter("debug_view", _debug_view)
		var hull: ShaderMaterial = _decor_hull_mats.get(kind) as ShaderMaterial
		if hull != null:
			ToonStyle.apply_params(hull)
			hull.set_shader_parameter("sway", 0.16 * ToonStyle.WIND_STRENGTH if is_grass else 0.0)
			hull.set_shader_parameter("wind_dir", Vector2(ToonStyle.WIND_DIR.x, ToonStyle.WIND_DIR.y))
			hull.set_shader_parameter("is_grass", 1.0 if is_grass else 0.0)
			hull.set_shader_parameter("gust", float(ToonStyle.SHADER_PARAMS.get("grass_gust", 0.35)))
			hull.set_shader_parameter("fade_near", float(ToonStyle.SHADER_PARAMS["grass_fade_near"]))
			hull.set_shader_parameter("fade_mid", float(ToonStyle.SHADER_PARAMS["grass_fade_mid"]))
			hull.set_shader_parameter("fade_far", float(ToonStyle.SHADER_PARAMS["grass_fade_far"]))
			ToonStyle.apply_fog(hull, _theme)
	var fm: ShaderMaterial = _grass_field_mat
	if fm != null:
		ToonStyle.apply_params(fm)
		fm.set_shader_parameter("root_color", Vector3(g_root.r, g_root.g, g_root.b))
		fm.set_shader_parameter("tip_color", Vector3(g_tip.r, g_tip.g, g_tip.b))
		fm.set_shader_parameter("dry_color", Vector3(g_dry.r, g_dry.g, g_dry.b))
		fm.set_shader_parameter("alt_root", Vector3(g_root.r, g_root.g, g_root.b))
		fm.set_shader_parameter("alt_tip", Vector3(g_tip.r, g_tip.g, g_tip.b))
		fm.set_shader_parameter("shadow_color", Vector3(g_sh.r, g_sh.g, g_sh.b))
		fm.set_shader_parameter("grass_shadow_pal", Vector3(g_sh.r, g_sh.g, g_sh.b))
		fm.set_shader_parameter("ao_color", ToonStyle.palette_color(_theme, 1, 0))
		fm.set_shader_parameter("sun_dir", light_dir)
		fm.set_shader_parameter("wind_dir", Vector2(ToonStyle.WIND_DIR.x, ToonStyle.WIND_DIR.y))
		fm.set_shader_parameter("sway", float(ToonStyle.SHADER_PARAMS["grass_field_sway"]) * ToonStyle.WIND_STRENGTH)
		fm.set_shader_parameter("gust", float(ToonStyle.SHADER_PARAMS["grass_field_gust"]))
		fm.set_shader_parameter("fade_near", float(ToonStyle.SHADER_PARAMS["grass_field_fade_near"]))
		fm.set_shader_parameter("fade_mid", float(ToonStyle.SHADER_PARAMS["grass_field_fade_mid"]))
		fm.set_shader_parameter("fade_far", float(ToonStyle.SHADER_PARAMS["grass_field_fade_far"]))
		fm.set_shader_parameter("blade_count", float(ToonStyle.SHADER_PARAMS["grass_field_blades"]))
		fm.set_shader_parameter("grass_field_height", float(ToonStyle.SHADER_PARAMS["grass_field_height"]))
		fm.set_shader_parameter("map_seed", seed)
		ToonStyle.apply_fog(fm, _theme)
		fm.set_shader_parameter("debug_view", _debug_view)
		_apply_hurricane_params(fm)

## A3 装饰密度场：世界坐标连续噪声决定"连片岛屿"，叠加坡度衰减与离水衰减。
## 同 center 重建两次结果完全一致（噪声是纯世界坐标函数，不依赖格索引/实例顺序）。
func _decor_density(wx: float, wz: float) -> float:
	# 两段低频 fbm：大尺度决定岛屿分布，小尺度做岛内疏密起伏。
	var big: float = TerrainKernel.value_noise(wx / 320.0, wz / 320.0, seed + 901)
	var fine: float = TerrainKernel.value_noise(wx / 110.0, wz / 110.0, seed + 902)
	var d: float = big * 0.68 + fine * 0.32
	# 岛屿阈值：value_noise 均值约 0.5，阈值抬到 0.47 让约一半区域完全不长草，
	# 形成连片空地/密岛对比（0.36 时处处有草，看不出岛屿）。
	return clampf((d - 0.47) / 0.22, 0.0, 1.0)


## 装饰几何按世界坐标确定性分布，中心跟随 P0/P1 高度缓存；
## P7：采样/排布搬到工作线程，主线程只按预算上传实例 —— recentre 不再卡玩家。
## 树/石不再被草地"岛屿阈值"限制： anywhere 都有可能长（近景也能看到），
## 只要坡度/离水条件通过；这样不会"永远只在远处有一圈奇怪剪影"。
func _rebuild_decor(cx: float, cz: float, force: bool = false) -> void:
	if _decor_root == null or _decor_mms.is_empty():
		return
	# 装饰窗口半径 720m；玩家移动不足 45m 不重排；同 seed/预设/vex/外部草状态才复用。
	var sig: String = "%d|%s|%.3f|%d|%.3f" % [seed, preset, vertical_exaggeration,
			int(external_grass_active),
			float(ToonStyle.SHADER_PARAMS.get("grass_density", 1.0))]
	var moved: float = Vector2(cx, cz).distance_to(_decor_center_committed)
	if not force and sig == _decor_sig and not is_nan(_decor_center_committed.x) \
			and moved < DECOR_REBUILD_DIST:
		return
	# 旧任务仍在飞 / 备用缓冲仍在上传：不抢先；等它结束后的下一帧再按最新中心重排。
	if force:
		_decor_force_pending = true
	if _decor_busy:
		if _decor_task >= 0 and WorkerThreadPool.is_task_completed(_decor_task):
			_poll_decor_result()
		if _decor_busy:
			return
	_decor_force_pending = false
	_decor_sig = sig
	# 把 _depth_rings 做快照，工作线程只读快照，避免与主线程 _apply_ring 写竞争。
	var rings_snapshot: Dictionary = {}
	for idx: int in [0, 1]:
		var src: Dictionary = _depth_rings.get(idx, {})
		if not src.is_empty():
			rings_snapshot[idx] = {
				"cx": float(src["cx"]), "cz": float(src["cz"]),
				"half": float(src["half"]), "n": int(src["n"]),
				"h": (src["h"] as PackedFloat32Array).duplicate(),
			}
	if rings_snapshot.size() < 2:
		# 地形高度环尚未应用到该中心：不能用空快照排布（会把树石全剔成 0），
		# 等下一帧 / 批次应用后再触发。
		_decor_sig = ""
		return
	# 快照中心必须与本次排布中心一致：高速飞行/传送时中心先提交、高度环稍后才应用，
	# 用旧中心的环快照采样新中心会把整片树石判成 NAN（装饰全空）。
	var r0c: Vector2 = Vector2(float(rings_snapshot[0]["cx"]), float(rings_snapshot[0]["cz"]))
	if r0c.distance_to(Vector2(cx, cz)) > center_snap * 0.5:
		_decor_sig = ""
		return
	var payload: Dictionary = {
		"cx": cx, "cz": cz,
		"rings": rings_snapshot, "sea": sea, "seed": seed,
		"vex": vertical_exaggeration, "ext": external_grass_active,
		"density_scale": float(ToonStyle.SHADER_PARAMS.get("grass_density", 1.0)),
	}
	_decor_busy = true
	_decor_version += 1
	payload["version"] = _decor_version
	_decor_payload = payload
	_decor_task = WorkerThreadPool.add_task(
			Callable(self, "_decor_build_thread").bind(payload), false, "decor_build")


## 工作线程：纯函数排布，产出三类 packed（每实例 16 float：basis9+origin3+custom4）。
func _decor_build_thread(payload: Dictionary) -> void:
	var cx: float = float(payload["cx"])
	var cz: float = float(payload["cz"])
	var rings: Dictionary = payload["rings"]
	var sea_v: float = float(payload["sea"])
	var seed_v: int = int(payload["seed"])
	var vex: float = float(payload["vex"])
	var ext: bool = bool(payload["ext"])
	var density_scale: float = float(payload["density_scale"])
	var lists: Dictionary = {"grass": [], "rock": [], "tree": []}
	var step_m: float = 18.0
	# P2-1：必须遍历【绝对世界格】，不能用相对玩家中心的 i/j。
	# 旧版 i/j 以 cx/cz 为原点，center 每吸附 22.5m（不是 18m 的整数倍）
	# 同一个世界点就会拿到不同的格索引 → 种类/位置/尺度全部变，树石“乱跑”。
	# 现在 i/j 直接是世界格坐标，hash 只依赖 seed + 世界坐标，与 recentre 无关。
	var span_m: float = 40.0 * step_m
	var gi_min: int = floori((cx - span_m) / step_m) - 1
	var gi_max: int = ceili((cx + span_m) / step_m) + 1
	var gj_min: int = floori((cz - span_m) / step_m) - 1
	var gj_max: int = ceili((cz + span_m) / step_m) + 1
	for j in range(gj_min, gj_max + 1):
		for i in range(gi_min, gi_max + 1):
			var wx: float = float(i) * step_m
			var wz: float = float(j) * step_m
			var h: float = _sample_height_from(rings, wx, wz)
			var beach_h: float = float(ToonStyle.SHADER_PARAMS.get("beach_height", 4.0))
			if is_nan(h) or h < sea_v + beach_h:
				continue
			var hx: float = _sample_height_from(rings, wx + step_m, wz)
			var hz: float = _sample_height_from(rings, wx, wz + step_m)
			if is_nan(hx) or is_nan(hz):
				continue
			var slope_sum: float = absf(hx - h) + absf(hz - h)
			if slope_sum > 14.0:
				continue
			var slope_fade: float = 1.0 - clampf(slope_sum / 14.0, 0.0, 1.0)
			var water_fade: float = clampf((h - sea_v - beach_h) / 9.0, 0.0, 1.0)
			var r_kind: float = TerrainKernel.hash2(i + 5000, j + 5000, seed_v)
			var kind: String = "grass"
			if r_kind > 0.93:
				kind = "tree"
			elif r_kind > 0.84:
				kind = "rock"
			# P0-2：不再因外部草海而全局关掉稀疏草层。改为“按距离补位”——
			# 外部草海只覆盖 0~104m，稀疏草层从 88m 起接手到 1100m，
			# 补上 104~300m 只有地表色带、没有立体草的覆盖断层。
			var ext_far_grass: bool = ext and kind == "grass"
			var count: int = 0
			if kind == "grass":
				# 草岛阈值保留（大片草地另有 GrassField/GrassScatter 负责）。
				var dens: float = _decor_density(wx, wz) * slope_fade * water_fade
				if dens > 0.12:
					count = int(floor(dens * density_scale * 2.4 + r_kind * 0.9))
					count = int(floor(float(count) * 0.35))
					if ext_far_grass:
						# 外部草海启用时：近处已成草海，稀疏层补的是 104~300m 远景，
						# 密度减半避免与草海边缘重叠过密，只做连续覆盖的“底”。
						count = maxi(1, int(floor(float(count) * 0.5)))
			else:
				# 树/石：不受草地岛屿阈值约束；近中景即可出现，单格 1~2 株。
				var prop: float = slope_fade * water_fade
				if prop > 0.18:
					count = 1 if r_kind < 0.965 else 2
			# 近景贴脸留空：草 24m，树/石 13m（原来是全类 24m，导致近处一棵树都没有）。
			# P0-2：外部草海启用时，补位草从 88m 起（草海 0~104m），避免两者在近景重叠。
			# 树/石不再做近景留空（旧 13m 留空会让玩家走近的树石在 recentre 后凭空消失）；
			# 只有稀疏补位草保留外部草海外缘 88m 的起始带。
			var clear_m: float = (88.0 if ext_far_grass else 24.0) if kind == "grass" else 0.0
			for n in range(count):
				var jx: float = TerrainKernel.hash2(i * 7 + n * 131 + 17, j * 3 - n * 59 + 41, seed_v + 33) - 0.5
				var jz: float = TerrainKernel.hash2(i * 3 - n * 71 + 91, j * 7 + n * 103 + 13, seed_v + 34) - 0.5
				var px: float = wx + jx * step_m * 0.85
				var pz: float = wz + jz * step_m * 0.85
				if clear_m > 0.0 and absf(px - cx) < clear_m and absf(pz - cz) < clear_m:
					continue
				# 88m 是方形留空的半宽，斜向会略近；再用欧氏距离兜底，确保补位草起于草海外缘。
				if ext_far_grass and Vector2(px - cx, pz - cz).length() < 88.0:
					continue
				var ph: float = _sample_height_from(rings, px, pz)
				if is_nan(ph) or ph < sea_v + beach_h:
					continue
				var r2: float = TerrainKernel.hash2(int(round(px * 0.1)) + n, int(round(pz * 0.1)) - n, seed_v + 11)
				var sc: float
				if kind == "tree":
					sc = 1.05 + r2 * 0.85   # 树高约 4~8m，中远景也能辨认
				elif kind == "rock":
					sc = 0.75 + r2 * 0.85
				else:
					sc = 0.7 + r2 * 0.9
				var pos: Vector3 = Vector3(px, ph * vex + 0.05, pz)
				var basis: Basis = Basis().rotated(Vector3.UP, r2 * TAU).scaled(Vector3(sc, sc, sc))
				var whash: float = TerrainKernel.hash2(int(round(px * 0.1)), int(round(pz * 0.1)), seed_v + 77)
				var wproj: float = px * ToonStyle.WIND_DIR.x + pz * ToonStyle.WIND_DIR.y
				var phase: float = fmod(whash * TAU + wproj * ToonStyle.WIND_WAVENUM, TAU)
				var amp: float = 0.85 + r2 * 0.30
				# custom.ba 存绝对世界 XZ：实例颜色/风相位/雾/云影不随中心变化。
				(lists[kind] as Array).append([basis, pos, phase, amp, px, pz])
	# 打包成 float，主线程按预算写入 MultiMesh。
	var packed: Dictionary = {}
	var counts: Dictionary = {}
	for kind: String in lists:
		var arr: Array = lists[kind]
		var buf: PackedFloat32Array = PackedFloat32Array()
		buf.resize(arr.size() * 16)
		for k in range(arr.size()):
			var e: Array = arr[k]
			var b: Basis = e[0]
			var p: Vector3 = e[1]
			var o: int = k * 16
			buf[o] = b.x.x; buf[o + 1] = b.x.y; buf[o + 2] = b.x.z
			buf[o + 3] = b.y.x; buf[o + 4] = b.y.y; buf[o + 5] = b.y.z
			buf[o + 6] = b.z.x; buf[o + 7] = b.z.y; buf[o + 8] = b.z.z
			buf[o + 9] = p.x; buf[o + 10] = p.y; buf[o + 11] = p.z
			buf[o + 12] = float(e[2]); buf[o + 13] = float(e[3])
			buf[o + 14] = float(e[4]); buf[o + 15] = float(e[5])
		packed[kind] = buf
		counts[kind] = arr.size()
	payload["result"] = {"packed": packed, "counts": counts, "cx": cx, "cz": cz}


## 主线程：工作线程完成 → 把新实例写进「备用缓冲」，上传时旧缓冲继续显示。
func _poll_decor_result() -> void:
	if not _decor_busy or _decor_task < 0:
		return
	if not WorkerThreadPool.is_task_completed(_decor_task):
		return
	WorkerThreadPool.wait_for_task_completion(_decor_task)
	_decor_task = -1
	var p: Dictionary = _decor_payload
	var res: Dictionary = p.get("result", {})
	if res.is_empty():
		_decor_busy = false
		return
	var cx: float = float(res["cx"])
	var cz: float = float(res["cz"])
	# custom.ba 已是绝对世界坐标，decor_center 固定 0（兼容旧字段仍写 0）。
	for kind: String in ["grass", "rock", "tree"]:
		var mat: ShaderMaterial = _decor_mats.get(kind) as ShaderMaterial
		var hull: ShaderMaterial = _decor_hull_mats.get(kind) as ShaderMaterial
		if mat != null:
			mat.set_shader_parameter("decor_center", Vector2.ZERO)
			mat.set_shader_parameter("cam_pos", _last_cam_pos)
		if hull != null:
			hull.set_shader_parameter("decor_center", Vector2.ZERO)
			hull.set_shader_parameter("cam_pos", _last_cam_pos)
		var slots: Array = _decor_buffers.get(kind, [])
		if slots.size() == 2:
			var inact: Dictionary = slots[1 - _decor_active_buf]
			var imm: MultiMesh = inact["mm"]
			imm.visible_instance_count = 0
			(inact["body"] as MultiMeshInstance3D).visible = false
			(inact["hull"] as MultiMeshInstance3D).visible = false
		_decor_upload_i[kind] = 0
	_decor_lists = res["packed"]
	_decor_req_center = Vector2(cx, cz)
	_last_decor_count = 0
	for kind: String in (res["counts"] as Dictionary):
		_last_decor_count += int((res["counts"] as Dictionary)[kind])
	_decor_uploading = true
	_decor_busy = true


## 主线程：按时间预算把 packed 列表写进备用 MultiMesh；全部写完后一次性切换，
## 旧缓冲在切换前一直可见 —— 树/石不会在 recentre 期间分批消失/闪烁。
func _apply_decor_budget(budget_us: int) -> void:
	if not _decor_uploading or _decor_lists.is_empty():
		return
	var t0: int = Time.get_ticks_usec()
	var inactive: int = 1 - _decor_active_buf
	var all_done: bool = true
	for kind: String in ["grass", "rock", "tree"]:
		var slots: Array = _decor_buffers.get(kind, [])
		if slots.size() != 2:
			continue
		var slot: Dictionary = slots[inactive]
		var mm: MultiMesh = slot["mm"]
		var buf: PackedFloat32Array = _decor_lists.get(kind, PackedFloat32Array()) as PackedFloat32Array
		var total: int = buf.size() / 16
		var k: int = int(_decor_upload_i.get(kind, 0))
		var start: int = k
		while k < total:
			if Time.get_ticks_usec() - t0 > budget_us:
				break
			var o: int = k * 16
			var basis: Basis = Basis(Vector3(buf[o], buf[o + 1], buf[o + 2]),
					Vector3(buf[o + 3], buf[o + 4], buf[o + 5]),
					Vector3(buf[o + 6], buf[o + 7], buf[o + 8]))
			var xf: Transform3D = Transform3D(basis, Vector3(buf[o + 9], buf[o + 10], buf[o + 11]))
			mm.set_instance_transform(k, xf)
			mm.set_instance_custom_data(k, Color(buf[o + 12], buf[o + 13], buf[o + 14], buf[o + 15]))
			k += 1
		if k != start or (total == 0 and k == 0):
			mm.visible_instance_count = k
		_decor_upload_i[kind] = k
		if k < total:
			all_done = false
	if not all_done:
		return
	# 全部上传完：切换激活缓冲，旧缓冲隐藏并清空可见计数。
	var old_active: int = _decor_active_buf
	_decor_active_buf = inactive
	for kind: String in ["grass", "rock", "tree"]:
		var slots: Array = _decor_buffers.get(kind, [])
		if slots.size() != 2:
			continue
		var new_slot: Dictionary = slots[inactive]
		var old_slot: Dictionary = slots[old_active]
		(new_slot["body"] as MultiMeshInstance3D).visible = true
		(new_slot["hull"] as MultiMeshInstance3D).visible = true
		(old_slot["body"] as MultiMeshInstance3D).visible = false
		(old_slot["hull"] as MultiMeshInstance3D).visible = false
		(old_slot["mm"] as MultiMesh).visible_instance_count = 0
		_decor_mms[kind] = new_slot["mm"]
	_decor_uploading = false
	_decor_busy = false
	_decor_center_committed = _decor_req_center


## P5 连片草地覆盖场：260m 大尺度决定"整片草海/整片空地"，
## 85m 中尺度只做海内疏密。阈值比稀疏草装饰低得多，所以是连片而不是单点。
## 纯世界坐标函数，换中心/换 LOD 后同一块地覆盖值不变。
func grass_cover_at(wx: float, wz: float) -> float:
	return _grass_cover(wx, wz)


## P9 高度图耦合：草密度倍率 + 草高倍率，随真实地形/参数变化。
## 输入 world_y 已含 vertical_exaggeration；slope01 来自草场高度格法线。
## 全纯函数（世界坐标 + seed/preset），同点同值，不依赖调用顺序。
## 返回 x=密度倍率(0..1.25)、y=草高倍率(0.55..1.35)。
func grass_traits_at(wx: float, wz: float, world_y: float, slope01: float) -> Vector2:
	# 湿度：中尺度低频噪声场，与 seed 绑定 —— 换 seed 草海分布/高低都变。
	var moist: float = TerrainKernel.value_noise(wx / 310.0, wz / 310.0, seed + 1901)
	var moist2: float = TerrainKernel.value_noise(wx / 96.0, wz / 96.0, seed + 1902)
	var wet: float = clampf(moist * 0.72 + moist2 * 0.28, 0.0, 1.0)
	# 坡度：陡坡草稀且矮（>50° 接近无草），与 floor_max_angle 语义一致。
	var slope_cut: float = 1.0 - TerrainKernel.ss((slope01 - 0.14) / 0.30)
	# 海拔：雪线以上压到 0；低海拔湿地更旺。用 sea 作基准，vex 直接参与 world_y。
	var sea_y: float = sea * maxf(vertical_exaggeration, 0.001)
	var high_cut: float = 1.0 - TerrainKernel.ss((world_y - sea_y - 760.0) / 420.0)
	var low_boost: float = 0.72 + 0.28 * TerrainKernel.ss((world_y - sea_y) / 60.0)
	# preset 影响气候带（通过 kernel_p 的湿度偏置），让不同预设的草海不同。
	var preset_dry: float = clampf(float(kernel_p.get("erode_dry", 0.38)), 0.0, 1.0)
	var climate: float = clampf(0.72 + 0.28 * (wet / maxf(preset_dry, 0.01)) * preset_dry, 0.55, 1.25)
	# 海岸排除：海面以下与沙滩带（beach_height 内）不产草——growth=0 会让草海实例塌成零尺寸。
	var vex_s: float = maxf(vertical_exaggeration, 0.001)
	var beach_s: float = float(ToonStyle.SHADER_PARAMS.get("beach_height", 4.0))
	var beach_f: float = maxf(float(ToonStyle.SHADER_PARAMS.get("beach_fade", 1.8)), 0.01)
	var shore: float = clampf(((world_y - sea_y) / vex_s - beach_s) / beach_f, 0.0, 1.0)
	shore = shore * shore * (3.0 - 2.0 * shore)
	var dens: float = clampf(climate * slope_cut * high_cut * low_boost, 0.0, 1.25) * shore
	var growth: float = clampf((0.62 + 0.73 * wet) * (0.70 + 0.30 * slope_cut) * low_boost,
			0.55, 1.35) * shore
	return Vector2(dens, growth)


func _grass_cover(wx: float, wz: float) -> float:
	var big: float = TerrainKernel.value_noise(wx / 260.0, wz / 260.0, seed + 1201)
	var mid: float = TerrainKernel.value_noise(wx / 85.0, wz / 85.0, seed + 1202)
	var d: float = big * 0.72 + mid * 0.28
	var bias: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_cover_bias", 0.34))
	var width: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_cover_width", 0.16))
	var t: float = clampf((d - bias) / maxf(width, 0.001), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)


func _clear_grass_field() -> void:
	# P1-2：全清（换 seed / 关外部草时）才走这里；普通 recentre 走增量路径。
	if _grass_field_root == null:
		return
	for child in _grass_field_root.get_children():
		child.free()  # 立即释放：回归工具同一帧取签名时不会混入上一代分块
	_grass_field_chunks.clear()
	_field_upload.clear()
	_field_pending_keys.clear()
	_field_active_keys.clear()
	_field_result.clear()
	_field_version += 1
	_last_grass_field_count = 0


## P5 高密度近景草丛。世界格点锚定在 (0,0)，不随 recentre 平移。
## P1-2 增量：按 chunk 世界坐标缓存，recentre 只移除离开视窗的 chunk、
## 对进入视窗的新 chunk 后台生成 + 分帧上传，不再全量 free 重建。
func _rebuild_grass_field(cx: float, cz: float) -> void:
	if _grass_field_root == null or _grass_field_mesh == null or _grass_field_mat == null:
		return
	var sig: String = "%d|%s|%.3f" % [seed, preset, vertical_exaggeration]
	if sig != _grass_field_sig:
		# 换 seed/preset/vex：缓存全部作废（确定性缓存键必须包含上游参数）。
		_grass_field_sig = sig
		_clear_grass_field()
	if external_grass_active:
		_clear_grass_field()
		return

	var radius: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_radius", 210.0))
	var chunk_m: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_chunk", 105.0))
	# 视窗内的 chunk 键集合（按 chunk 中心到玩家的距离判断，带一格余量做预热）。
	var want: Dictionary = {}
	var ci0: int = floori((cx - radius) / chunk_m) - 1
	var ci1: int = ceili((cx + radius) / chunk_m) + 1
	var cj0: int = floori((cz - radius) / chunk_m) - 1
	var cj1: int = ceili((cz + radius) / chunk_m) + 1
	for cj in range(cj0, cj1 + 1):
		for ci in range(ci0, ci1 + 1):
			var wx: float = (float(ci) + 0.5) * chunk_m
			var wz: float = (float(cj) + 0.5) * chunk_m
			if Vector2(wx - cx, wz - cz).length() <= radius + chunk_m:
				want[Vector2i(ci, cj)] = true

	# ① 移除离开视窗的 chunk（正常移动每次只涉及 1~2 块）。
	for key: Vector2i in _grass_field_chunks.keys():
		if not want.has(key):
			var mi: MultiMeshInstance3D = _grass_field_chunks[key] as MultiMeshInstance3D
			if mi != null and is_instance_valid(mi):
				mi.free()
			_grass_field_chunks.erase(key)
	_field_result_lock.lock()
	for key: Vector2i in _field_result.keys():
		if not want.has(key):
			_field_result.erase(key)
	_field_result_lock.unlock()
	for i in range(_field_upload.size() - 1, -1, -1):
		if not want.has(_field_upload[i]):
			_field_upload.remove_at(i)

	# ② 收集缺失 chunk（尚未生成、也不在待上传队列），送后台一次性生成。
	var new_keys: Array[Vector2i] = []
	for key: Vector2i in want:
		if _grass_field_chunks.has(key) or _field_upload.has(key):
			continue
		_field_result_lock.lock()
		var cached: bool = _field_result.has(key)
		_field_result_lock.unlock()
		if cached:
			_field_upload.append(key)
		else:
			new_keys.append(key)
	if not new_keys.is_empty():
		_launch_field_gen(new_keys, cx, cz)

	_grass_field_mat.set_shader_parameter("field_center", Vector2.ZERO)
	_grass_field_mat.set_shader_parameter("cam_pos", _last_cam_pos)
	_recount_grass_field()


## 后台生成新 chunk：产出每实例 16 float（xform 9 + origin 3 + custom 4）。
func _launch_field_gen(keys: Array[Vector2i], cx: float, cz: float) -> void:
	if _field_task >= 0 and WorkerThreadPool.is_task_completed(_field_task):
		WorkerThreadPool.wait_for_task_completion(_field_task)
		_field_task = -1
	if _field_task >= 0:
		# 已有在飞任务：新进视窗的 chunk 必须暂存，否则玩家停下后这批块永远缺失。
		for k: Vector2i in keys:
			if not _field_pending_keys.has(k):
				_field_pending_keys.append(k)
		return
	for k: Vector2i in _field_pending_keys:
		if not keys.has(k):
			keys.append(k)
	_field_pending_keys.clear()
	var rings_snapshot: Dictionary = {}
	for idx: int in [0, 1]:
		var src: Dictionary = _depth_rings.get(idx, {})
		if not src.is_empty():
			rings_snapshot[idx] = {
				"cx": float(src["cx"]), "cz": float(src["cz"]),
				"half": float(src["half"]), "n": int(src["n"]),
				"h": (src["h"] as PackedFloat32Array).duplicate(),
			}
	var payload: Dictionary = {
		"keys": keys, "rings": rings_snapshot, "seed": seed, "sea": sea,
		"vex": vertical_exaggeration, "version": _field_version,
	}
	_field_active_keys = keys.duplicate()
	_field_task = WorkerThreadPool.add_task(
			Callable(self, "_field_gen_thread").bind(payload), false, "grass_field_gen")


func _field_gen_thread(payload: Dictionary) -> void:
	var keys: Array = payload["keys"]
	var rings: Dictionary = payload["rings"]
	var seed_v: int = int(payload["seed"])
	var sea_v: float = float(payload["sea"])
	var vex: float = float(payload["vex"])
	var step_m: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_step", 1.9))
	var radius: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_radius", 210.0))
	var chunk_m: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_chunk", 105.0))
	var inner: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_inner", 150.0))
	var out: Dictionary = {}
	for kv in keys:
		var key: Vector2i = kv
		var packed: PackedFloat32Array = PackedFloat32Array()
		var x0: float = float(key.x) * chunk_m
		var z0: float = float(key.y) * chunk_m
		var i0: int = floori(x0 / step_m)
		var i1: int = ceili((x0 + chunk_m) / step_m)
		var j0: int = floori(z0 / step_m)
		var j1: int = ceili((z0 + chunk_m) / step_m)
		var beach_h: float = float(ToonStyle.SHADER_PARAMS.get("beach_height", 4.0))
		for j in range(j0, j1 + 1):
			for i in range(i0, i1 + 1):
				var wx: float = float(i) * step_m
				var wz: float = float(j) * step_m
				var cover: float = _grass_cover(wx, wz)
				if cover <= 0.02:
					continue
				var h: float = _sample_height_from(rings, wx, wz)
				if is_nan(h) or h < sea_v + beach_h:
					continue
				var hx: float = _sample_height_from(rings, wx + step_m, wz)
				var hz: float = _sample_height_from(rings, wx, wz + step_m)
				if is_nan(hx) or is_nan(hz):
					continue
				var slope: float = absf(hx - h) + absf(hz - h)
				var slope_fade: float = 1.0 - clampf((slope - 4.0) / 8.0, 0.0, 1.0)
				var water_fade: float = clampf((h - sea_v - beach_h) / 2.5, 0.0, 1.0)
				if slope_fade <= 0.0 or water_fade <= 0.0:
					continue
				if TerrainKernel.hash2(i * 3 - 11, j * 7 + 19, seed_v + 55) > slope_fade * water_fade:
					continue
				var r0: float = TerrainKernel.hash2(i + 9101, j - 7303, seed_v)
				var dens: float = cover * slope_fade * water_fade
				if r0 > dens * 1.05:
					continue
				var jx: float = TerrainKernel.hash2(i * 13 + 7, j * 5 - 3, seed_v + 1203) - 0.5
				var jz: float = TerrainKernel.hash2(i * 5 - 9, j * 11 + 23, seed_v + 1204) - 0.5
				var px: float = wx + jx * step_m * 0.75
				var pz: float = wz + jz * step_m * 0.75
				var ph: float = _sample_height_from(rings, px, pz)
				if is_nan(ph) or ph < sea_v + beach_h:
					continue
				var ck: Vector2i = Vector2i(floori(px / chunk_m), floori(pz / chunk_m))
				if ck != key:
					continue  # 抖动跨界的点归其所属 chunk，避免重复/遗漏
				var r1: float = TerrainKernel.hash2(i * 7 + 31, j * 3 - 17, seed_v + 1205)
				var r2: float = TerrainKernel.hash2(i * 3 - 29, j * 7 + 13, seed_v + 1206)
				var sc: float = 0.92 + r1 * 0.16
				var sy: float = 0.82 + r2 * 0.38
				var basis: Basis = Basis().rotated(Vector3.UP, r1 * TAU).scaled(Vector3(sc, sy, sc))
				var origin: Vector3 = Vector3(px, ph * vex + 0.02, pz)
				var whash: float = TerrainKernel.hash2(int(round(px * 0.1)), int(round(pz * 0.1)), seed_v + 77)
				var wproj: float = px * ToonStyle.WIND_DIR.x + pz * ToonStyle.WIND_DIR.y
				var phase: float = fmod(whash * TAU + wproj * ToonStyle.WIND_WAVENUM, TAU)
				var amp: float = 0.82 + r2 * 0.36
				# 16 float: basis col-major 9 + origin 3 + custom(phase,amp,wx,wz) 4
				for c in range(3):
					var v: Vector3 = basis[c]
					packed.append(v.x); packed.append(v.y); packed.append(v.z)
				packed.append(origin.x); packed.append(origin.y); packed.append(origin.z)
				packed.append(phase); packed.append(amp); packed.append(px); packed.append(pz)
		out[key] = packed
	if int(payload["version"]) != _field_version or not is_instance_valid(self):
		return
	_field_result_lock.lock()
	for key: Vector2i in out:
		_field_result[key] = out[key]
	_field_result_lock.unlock()


## 主线程分帧上传：每帧至多 FIELD_UPLOAD_BUDGET 个 chunk，避免 recentre 帧一次性上传全部实例。
func _poll_field_upload(budget: int = 2) -> void:
	if _field_task >= 0 and WorkerThreadPool.is_task_completed(_field_task):
		WorkerThreadPool.wait_for_task_completion(_field_task)
		_field_task = -1
		# 后台算完的 chunk 立刻入上传队列：不能等下一次 recentre，
		# 否则玩家一停下，最后一批草就永远不会上屏。
		for k: Vector2i in _field_active_keys:
			if not _grass_field_chunks.has(k) and not _field_upload.has(k):
				_field_upload.append(k)
		_field_active_keys.clear()
		# 任务在飞期间攒下的新 chunk，趁本帧补发一次；不依赖玩家继续移动。
		if not _field_pending_keys.is_empty() and not is_nan(_center_committed.x):
			_rebuild_grass_field(_center_committed.x, _center_committed.y)
	var used: int = 0
	while _field_upload.size() > 0 and used < budget:
		var key: Vector2i = _field_upload[0]
		_field_result_lock.lock()
		var packed: Variant = _field_result.get(key)
		_field_result_lock.unlock()
		if packed == null:
			_field_upload.remove_at(0)  # 任务被作废，等下轮重新生成
			continue
		var data: PackedFloat32Array = packed as PackedFloat32Array
		if _grass_field_chunks.has(key):
			_field_upload.remove_at(0)
			continue
		var count: int = int(data.size()) / 16
		var mm: MultiMesh = MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_custom_data = true
		mm.mesh = _grass_field_mesh as Mesh
		mm.instance_count = count
		for k in range(count):
			var b: int = k * 16
			var xform: Transform3D = Transform3D(
					Vector3(data[b], data[b + 1], data[b + 2]),
					Vector3(data[b + 3], data[b + 4], data[b + 5]),
					Vector3(data[b + 6], data[b + 7], data[b + 8]),
					Vector3(data[b + 9], data[b + 10], data[b + 11]))
			mm.set_instance_transform(k, xform)
			mm.set_instance_custom_data(k, Color(data[b + 12], data[b + 13], data[b + 14], data[b + 15]))
		var mi: MultiMeshInstance3D = MultiMeshInstance3D.new()
		mi.name = "GrassChunk_%d_%d" % [key.x, key.y]
		mi.multimesh = mm
		mi.material_override = _grass_field_mat as Material
		# 与 L0 单株草一致：P5 草皮只接收阴影，不投高密度细碎 shadow（避免噪点与额外 shadow pass）。
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		_grass_field_root.add_child(mi)
		_grass_field_chunks[key] = mi
		_field_upload.remove_at(0)
		used += 1
	if used > 0:
		_recount_grass_field()


func _recount_grass_field() -> void:
	var total: int = 0
	for key: Vector2i in _grass_field_chunks:
		var mi: MultiMeshInstance3D = _grass_field_chunks[key] as MultiMeshInstance3D
		if mi != null and mi.multimesh != null:
			total += mi.multimesh.instance_count
	_last_grass_field_count = total


## P6 外部高密度草海开关：切换时清掉/重建内置草层，保证瞬时一致（不等下次 recentre）。
func set_external_grass(active: bool) -> void:
	if active == external_grass_active:
		return
	external_grass_active = active
	if _grass_field_root != null:
		_grass_field_root.visible = not active
	if is_nan(_center_committed.x):
		return
	_rebuild_decor(_center_committed.x, _center_committed.y, true)
	_rebuild_grass_field(_center_committed.x, _center_committed.y)


## 把当前主题的色板/太阳/雾参数写进一个卡通材质。
func _apply_palette_params(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	var t: Dictionary = ToonStyle.theme(_theme)
	ToonStyle.apply_params(mat)  # 集中数值调参（色阶/刻面/抖动/雾距）
	mat.set_shader_parameter("palette_tex", _palette_tex)
	mat.set_shader_parameter("sun_dir", t["sun_dir"])
	mat.set_shader_parameter("fog_color", t["fog"])
	mat.set_shader_parameter("sea_level", sea)
	# 坡度可走性阈值（F2 调试视图 8）：cos(可走角)，与角色 floor_max_angle 同源。
	mat.set_shader_parameter("walk_cos", cos(deg_to_rad(float(ToonStyle.SHADER_PARAMS["walkable_angle_deg"]))))
	# S2 草地层（L0–L3 地表草色，300m 外渐隐为 L4 基础群系色）：参数集中在 ToonStyle。
	mat.set_shader_parameter("wind_dir", Vector2(ToonStyle.WIND_DIR.x, ToonStyle.WIND_DIR.y))
	var sp: Dictionary = ToonStyle.SHADER_PARAMS
	mat.set_shader_parameter("grass_ground_strength", float(sp.get("grass_ground_strength", 0.92)))
	mat.set_shader_parameter("grass_ground_end", float(sp.get("grass_ground_end", 300.0)))
	mat.set_shader_parameter("grass_ground_fade", float(sp.get("grass_ground_fade", 110.0)))
	# 地表草色与草海同源：与 GrassScatter.apply_theme 用同一组色板值（sRGB 空间混色，末尾统一转线性）。
	var gc: Dictionary = ToonStyle.grass_colors(_theme)
	var g_root: Color = gc["root"]
	var g_tip: Color = gc["tip"]
	var g_dry: Color = gc["dry"]
	mat.set_shader_parameter("grass_root_col", Vector3(g_root.r, g_root.g, g_root.b))
	mat.set_shader_parameter("grass_tip_col", Vector3(g_tip.r, g_tip.g, g_tip.b))
	mat.set_shader_parameter("grass_dry_col", Vector3(g_dry.r, g_dry.g, g_dry.b))
	# S1 风格化草影：与覆盖场/草海同 seed、同覆盖阈值（数值在 ToonStyle 单点调参）。
	mat.set_shader_parameter("map_seed", seed)
	mat.set_shader_parameter("cover_bias", float(sp.get("grass_field_cover_bias", 0.28)))
	mat.set_shader_parameter("cover_width", float(sp.get("grass_field_cover_width", 0.16)))
	mat.set_shader_parameter("grass_shadow_strength", float(sp.get("grass_shadow_strength", 0.78)))
	mat.set_shader_parameter("grass_shadow_contact", float(sp.get("grass_shadow_contact", 0.20)))
	mat.set_shader_parameter("grass_shadow_proj", float(sp.get("grass_shadow_proj", 1.5)))
	# S3 真方向光阴影：地形 shadow map 暗部强度（与 S1 草影同一套暗部配色）。
	mat.set_shader_parameter("cast_shadow_strength", float(sp.get("cast_shadow_strength", 0.78)))
	# 海岸沙滩带：海平面以上 beach_height 内铺沙色并停长草/停落地面草影（与 CoverageField 同参）。
	mat.set_shader_parameter("beach_height", float(sp.get("beach_height", 4.0)))
	mat.set_shader_parameter("beach_fade", float(sp.get("beach_fade", 1.8)))


## 每环的 LOD 衰减：近环保留全部刻面/抖动，远环逐渐收敛避免噪点闪烁。
func _ring_fade(index: int) -> float:
	var fades: Array = [1.0, 0.72, 0.42, 0.28, 0.20, 0.16, 0.12]
	if index < fades.size():
		return float(fades[index])
	return 0.1


func _apply_ring_style(mat: ShaderMaterial, index: int) -> void:
	_apply_palette_params(mat)
	var d: Array = _rings[index]["def"]
	var step_m: float = (float(d[1]) * 2.0) / float(int(d[2]) - 1)
	mat.set_shader_parameter("cell_size", step_m)
	mat.set_shader_parameter("lod_fade", _ring_fade(index))
	mat.set_shader_parameter("vex", vertical_exaggeration)
	# 调试可视化：每环一个区分色（F2 的 LOD 环着色模式用）
	var hue: float = float(index) / 7.0
	mat.set_shader_parameter("debug_tint", Color.from_hsv(hue, 0.75, 0.95))


## 调试可视化：0=正常 1=LOD环着色 2=法向 3=色板索引 4=面片拼色密度。
func set_debug_view(mode: int) -> void:
	_debug_view = mode
	var all: Array = [_terrain_mat]
	for r: Dictionary in _rings:
		for key: String in ["displace_mat", "cpu_mat"]:
			var m: ShaderMaterial = r.get(key) as ShaderMaterial
			if m != null:
				all.append(m)
	for kind: String in _decor_mats:
		all.append(_decor_mats[kind])
	all.append(_grass_field_mat)
	for m: ShaderMaterial in all:
		if m != null:
			m.set_shader_parameter("debug_view", mode)


## P9：把飓风参数从 ToonStyle 集中表灌进草 shader（两套草地着色器同参）。
static func _apply_hurricane_params(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	var p: Dictionary = ToonStyle.SHADER_PARAMS
	mat.set_shader_parameter("hurricane_on", 1.0)
	mat.set_shader_parameter("hurricane_period", float(p.get("grass_hurricane_period", 54.0)))
	mat.set_shader_parameter("hurricane_peak", float(p.get("grass_hurricane_peak", 0.10)))
	mat.set_shader_parameter("hurricane_strength", float(p.get("grass_hurricane_strength", 2.6)))
	mat.set_shader_parameter("hurricane_wavelength", float(p.get("grass_hurricane_wavelength", 42.0)))
	mat.set_shader_parameter("hurricane_speed", float(p.get("grass_hurricane_speed", 26.0)))


## P8：昼夜循环中间态的**轻量**同步 —— 每帧只刷方向/雾色/水面色等 uniform，
## 不重建色板纹理、不重刷全部数值参数、不发 theme_changed。
## 色板纹理本身由 Main 以 5Hz 调用 set_theme(name, true) 更新，避免每帧重建材质。
func apply_live_look(bundle: Dictionary) -> void:
	var sun_dir_v: Vector3 = bundle.get("sun_dir", bundle.get("light_dir", Vector3.DOWN))
	if _terrain_mat != null:
		_terrain_mat.set_shader_parameter("sun_dir", sun_dir_v)
		_terrain_mat.set_shader_parameter("fog_color", bundle["fog"])
	for r: Dictionary in _rings:
		for key: String in ["displace_mat", "cpu_mat"]:
			var mat: ShaderMaterial = r.get(key) as ShaderMaterial
			if mat != null:
				mat.set_shader_parameter("sun_dir", sun_dir_v)
				mat.set_shader_parameter("fog_color", bundle["fog"])
	var live_fog: Color = bundle.get("fog", Color(0.74, 0.85, 0.91))
	for kind: String in _decor_mats:
		var mat: ShaderMaterial = _decor_mats[kind] as ShaderMaterial
		if mat != null:
			mat.set_shader_parameter("sun_dir", sun_dir_v)
			mat.set_shader_parameter("fog_color", live_fog)
		var hull: ShaderMaterial = _decor_hull_mats.get(kind) as ShaderMaterial
		if hull != null:
			hull.set_shader_parameter("fog_color", live_fog)
	if _grass_field_mat != null:
		_grass_field_mat.set_shader_parameter("sun_dir", sun_dir_v)
		_grass_field_mat.set_shader_parameter("fog_color", live_fog)
	# 水面不吃 sun_dir，但昼夜雾色/水色必须跟随同一包，否则夜里水面发白。
	_apply_water_theme(_water_near_mat)
	_apply_water_theme(_water_far_mat)


## name 为静态档名（day/dusk/night）；live=true 时色板/水/装饰取
## ToonStyle.live_bundle（昼夜循环的中间态），并把 _theme 留作档名占位以兼容 HUD。
func set_theme(name: String, live: bool = false) -> void:
	if not live and not ToonStyle.theme_names().has(name):
		return
	_theme = name
	_palette_tex = ToonStyle.palette_texture(name)
	_apply_palette_params(_terrain_mat)
	for r: Dictionary in _rings:
		for key: String in ["displace_mat", "cpu_mat"]:
			var mat: ShaderMaterial = r.get(key) as ShaderMaterial
			if mat != null:
				_apply_ring_style(mat, _rings.find(r))
	_apply_water_theme(_water_near_mat)
	_apply_water_theme(_water_far_mat)
	_apply_decor_theme()
	theme_changed.emit(name)


func _apply_config() -> void:
	kernel_p = TerrainParams.params_for(preset)
	sea = TerrainParams.sea_for(preset)
	# 交互尺度：比离线生产脚本粗得多，保证实时帧率。
	# step 200→400 让单块 D8 分析从 28×28=784 格降到 16×16=256 格，
	# 冷启动 block 分析从 ~195ms 降到 ~65ms（water_at 是最大热点）。
	TerrainFluvial.configure({
		"chunk": 4000.0, "step": 400.0, "halo": 3,
		"flow_max_steps": 64.0, "flow_thr_q": 0.84,
	})


## 应用挡位：一次性切换环表 + 所有派生常量。
## 首次调用（_rings 为空）只设置参数，由 _ready 继续建环；
## 运行时切换则复用换档基础设施：旧环保留到新批次全部就绪再退场，
## epoch 作废旧任务，避免换挡瞬间露出空带或角色踩空。
func apply_profile(id: String) -> bool:
	var b: Dictionary = TerrainLODProfile.build(TerrainLODProfile.config_for(id))
	if b.is_empty() or b.has("error"):
		return false
	_profile = b
	profile_id = id
	ring_defs_near = b["near"]
	ring_defs_mid = b["mid"]
	ring_defs_high = b["high"]
	center_snap = float(b["center_snap"])
	grad_step = float(b["grad_step"])
	hydro_edge = float(b["hydro_edge"])
	hydro_fade_width = float(b["hydro_fade"])
	sea_gap_r0 = float(b["sea_gap_r0"])
	sea_gap_r1 = float(b["sea_gap_r1"])
	alt_enter_mid = float(b["alt_enter_mid"])
	alt_exit_mid = float(b["alt_exit_mid"])
	alt_enter_high = float(b["alt_enter_high"])
	alt_exit_high = float(b["alt_exit_high"])
	# 高度档可能在新挡位下超出范围（环数变化），回到近景档最安全。
	lod_mode = 0
	if _rings.is_empty():
		return true
	_rebuild_all_rings()
	return true


## 重建全部环：旧环挂起等待新批次，旧任务用 epoch 作废。
func _rebuild_all_rings() -> void:
	_ring_epoch += 1
	_generation += 1
	_cancel_pending_jobs()  # P1-1：旧 epoch 的 GPU job 立即释放
	_result_lock.lock()
	_results.clear()
	_result_lock.unlock()
	_pending_data.clear()
	_depth_rings.clear()
	_pending_mode = -1
	for r: Dictionary in _rings:
		_retired_nodes.append(r["node"])
	_rings.clear()
	var defs: Array = _ring_defs()
	for i in range(defs.size()):
		var d: Array = defs[i]
		var node: MeshInstance3D = MeshInstance3D.new()
		node.name = "Ring_" + str(d[0])
		add_child(node)
		_rings.append({
			"node": node, "center": Vector2(NAN, NAN), "def": d,
			"task": -1, "result": null, "revision": 0, "pending": null,
			"want": Vector2(NAN, NAN), "cached": null, "cached_base": null,
		})
	_center_committed = Vector2(NAN, NAN)
	recentre(true)


func configure(p_new_seed: int, p_preset: String, p_hydro: bool, p_lod: bool) -> void:
	seed = p_new_seed
	preset = p_preset
	use_hydro = p_hydro
	use_lod = p_lod
	_apply_config()
	if _sea_plane != null:
		_sea_plane.position.y = sea - SEA_DROP - SEA_FAR_SINK
	if _near_water != null:
		_near_water.position.y = sea - SEA_DROP
	if _sea_body != null:
		_sea_body.position.y = sea - 1.0
	_water_near_mat.set_shader_parameter("sea_level", sea)
	_water_far_mat.set_shader_parameter("sea_level", sea)
	_cancel_pending_jobs()  # P1-1：换 seed 时旧 GPU job 作废
	_retire_old_rings()
	_clear_grass_field()
	_last_grass_field_count = 0
	_depth_rings.clear()
	_pending_data.clear()
	_pending_mode = -1
	_center_committed = Vector2(NAN, NAN)
	_decor_center_committed = Vector2(NAN, NAN)
	_decor_sig = ""
	_decor_force_pending = false
	for r in _rings:
		r["center"] = Vector2(NAN, NAN)
		r["want"] = Vector2(NAN, NAN)
		r["cached"] = null
		r["cached_base"] = null
		var node: MeshInstance3D = r["node"]
		node.mesh = null
		var old_body: StaticBody3D = node.get_node_or_null("Collision") as StaticBody3D
		if old_body != null:
			old_body.queue_free()
	TerrainFluvial.clear_cache()
	recentre(true)


func recentre(force: bool = false) -> void:
	# 海面与海面碰撞始终跟随玩家，避免固定原点时远处出现裁剪边缘。
	if _sea_plane != null:
		_sea_plane.position.x = center.x
		_sea_plane.position.z = center.y
	if _near_water != null:
		_near_water.position.x = center.x
		_near_water.position.z = center.y
	if _sea_body != null:
		_sea_body.position.x = center.x
		_sea_body.position.z = center.y

	# 关键修复（高速移动批次饥饿）：一批环任务在飞期间不改变提交中心，
	# 上一批完成并应用后再立刻提交下一批。旧实现每次 recentre 都把
	# _center_committed 推到玩家最新位置，冲刺时旧批次返回即被判过期丢弃，
	# 导致地形/草高度/装饰在高速下长时间不刷新。
	var want: Vector2 = snapped_center(center, center_snap)
	if force:
		_force_recentre = true
	var busy: bool = not _pending_data.is_empty()
	if not busy:
		for r: Dictionary in _rings:
			if int(r["task"]) >= 0 or r.get("pending") != null:
				busy = true
				break
	if busy or _rings.is_empty():
		return
	var need: bool = _force_recentre or is_nan(_center_committed.x) \
			or want.distance_to(_center_committed) >= center_snap * 0.5
	if not need:
		return
	_force_recentre = false
	_center_committed = want
	_generation += 1
	_pending_data.clear()
	for i in range(_rings.size()):
		_submit_ring(i, want)


func _submit_ring(index: int, want: Vector2) -> void:
	var r: Dictionary = _rings[index]
	var d: Array = r["def"]
	# 注意：不在这里改 r["center"]。center 代表"当前正在渲染的网格中心"，
	# 必须等新网格应用时才切换（见 _apply_ring）。否则后台生成期间
	# 逻辑中心已前移、渲染网格还在原处，边界会短暂错配。
	r["want"] = want
	r["revision"] = int(r["revision"]) + 1
	# 把下一环 step 随任务一起发过去：后台不再读全局环表，换档时
	# 在途任务也不会用新档定义去算旧档的 T-junction 吸附。
	var defs: Array = _ring_defs()
	var next_step: float = 0.0
	if index + 1 < defs.size():
		var nd: Array = defs[index + 1]
		next_step = (float(nd[1]) * 2.0) / float(int(nd[2]) - 1)
	# P1-1：不再在主线程同步 bake（旧实现 7 连 _rd.sync + buffer_get_data）。
	# 这里只“提交”compute（begin_bake 立即返回），把 job 挂到环上；
	# _poll_gpu_jobs() 每帧最多取回一个已算完的 job 再启动工作线程。
	# job==null（GPU 不可用）时直接以 gpu=null 启动工作线程，走 CPU 回退。
	var payload_gpu: Variant = null
	var gpu_job: Variant = null
	var gpu_step: float = (float(d[1]) * 2.0) / float(int(d[2]) - 1)
	gpu_job = TerrainGPUBaker.begin_bake(seed, kernel_p, want.x, want.y,
			gpu_step, int(d[2]), grad_step, sea,
			TerrainParams.island_cfg(str(preset)))

	var payload: Dictionary = {
		"index": index, "revision": int(r["revision"]),
		"generation": _generation, "epoch": _ring_epoch,
		"next_step": next_step, "gpu": payload_gpu,
		"seed": seed, "preset": preset,
		"cx": want.x, "cz": want.y,
		"half_span": float(d[1]), "n": int(d[2]), "tier": int(d[3]),
		"r0": float(d[4]), "r1": float(d[5]), "hydro": bool(d[6]),
		"kernel_p": kernel_p.duplicate(true),
		"sea": sea, "use_hydro": use_hydro, "use_lod": use_lod,
		"vex": vertical_exaggeration,
		# 挡位相关的派生常量随任务携带快照：换挡时旧任务不会被新挡位污染。
		"grad_step": grad_step,
		"hydro_edge": hydro_edge, "hydro_fade": hydro_fade_width,
		"gap_r0": sea_gap_r0, "gap_r1": sea_gap_r1,
		"cached": r["cached"],
		"cached_base": r["cached_base"],
	}
	r["pending"] = {"payload": payload, "job": gpu_job}
	if gpu_job == null:
		_launch_ring_worker(index)


## 用已在 pending 里的 payload 启动工作线程（GPU 数据就绪或 CPU 回退时调用）。
func _launch_ring_worker(index: int) -> void:
	var r: Dictionary = _rings[index]
	var pending: Variant = r.get("pending")
	if pending == null:
		return
	var payload: Dictionary = (pending as Dictionary)["payload"]
	# 近环高优先级：玩家脚下的 P0/L0 必须最先得到更新，
	# 否则远环的重算会把近环挤在线程池队列后面造成可见延迟。
	var high_priority: bool = index <= 1
	var callable: Callable = Callable(self, "_build_ring_async").bind(payload)
	var task: int = WorkerThreadPool.add_task(callable, high_priority,
			"terrain_ring_%d" % index)
	r["task"] = task
	r["pending"] = null


## P1-1：① 先把本帧所有 prepared job 一次性 submit（Godot 4.7 一个
## compute list 只允许一次 submit，必须攒批）；② 每帧取回至多一个已算完的 job，
## 避免多环 sync 集中在同一帧。只有 pending 存在（环已提交但 worker 未启动）才处理。
func _poll_gpu_jobs(budget: int = 1) -> void:
	# ① 攒批提交：frame==-1 表示 begin_bake 已分配 RID 但尚未 dispatch。
	var prepared: Array = []
	for r: Dictionary in _rings:
		var p0: Variant = r.get("pending")
		if p0 == null:
			continue
		var j0: Variant = (p0 as Dictionary).get("job")
		if j0 != null and int((j0 as Dictionary).get("frame", -1)) < 0:
			prepared.append(j0)
	if not prepared.is_empty():
		TerrainGPUBaker.submit_jobs(prepared)

	# ② 取回已跨帧的 job（每帧限 budget 个，摊薄 sync 尖峰）。
	var used: int = 0
	for i in range(_rings.size()):
		if used >= budget:
			break
		var r: Dictionary = _rings[i]
		var pending: Variant = r.get("pending")
		if pending == null:
			continue
		var pd: Dictionary = pending as Dictionary
		var job: Variant = pd.get("job")
		if job == null:
			continue  # CPU 回退路径，_submit_ring 已直接启动 worker
		var jd: Dictionary = job as Dictionary
		if not TerrainGPUBaker.job_ready(jd):
			continue
		var gpu: Variant = TerrainGPUBaker.finish_bake(jd)
		# 旧 epoch 的任务：数据丢弃，job 已在 finish_bake 内释放 RID。
		if int(pd["payload"].get("epoch", -1)) != _ring_epoch:
			r["pending"] = null
			continue
		pd["payload"]["gpu"] = gpu
		_launch_ring_worker(i)
		used += 1


func _build_ring_async(payload: Dictionary) -> void:
	# 档位切换会让任务携带的环索引失效；在写结果前先过滤，避免旧档结果
	# 落进新档的 _results 槽位被误应用。
	if int(payload.get("epoch", -1)) != _ring_epoch:
		return
	var data: Dictionary = _build_ring_thread(payload)
	# 场景可能在生成途中被销毁（退出游戏 / 切场景），此时丢弃结果。
	if not is_instance_valid(self):
		return
	if int(payload.get("epoch", -1)) != _ring_epoch:
		return
	_ensure_lock()
	_result_lock.lock()
	_results[int(payload["index"])] = data
	_result_lock.unlock()


func _process(delta: float) -> void:
	_ensure_lock()
	# P1-1：每帧至多取回一个已算完的 GPU 烘焙 job，再启动该环工作线程。
	# 把 recentre 时 7 连 _rd.sync 的尖峰摊到后续帧。
	_poll_gpu_jobs(1)
	# P1-2：草场 chunk 分帧上传（后台算、主线程小批量写）。
	_poll_field_upload(2)
	# P7：装饰重建分帧上传（后台算、主线程小批量写），避免 recentre 时卡住玩家。
	_poll_decor_result()
	# 水面海底深度图：工作线程算完整张图后主线程只上传一次。
	_poll_depth_texture()
	if _decor_uploading:
		_apply_decor_budget(3000)
	var now: float = Time.get_ticks_msec() * 0.001
	# 色带雾按相机距离计算（不依赖引擎物理雾）；水面波相位随时间推进。
	var cam: Camera3D = get_viewport().get_camera_3d()
	if cam != null:
		var cp: Vector3 = cam.global_position
		_last_cam_pos = cp
		# A5 视锥剔除：逐批测试 MultiMesh 包围盒，视锥外整批隐藏。
		# 连片草丛是分块 MultiMesh，用更近的 fade_far 剔除，避免远处白算 7 叶/簇。
		for root: Node3D in [_decor_root, _grass_field_root]:
			if root == null:
				continue
			var is_field: bool = root == _grass_field_root
			var max_d: float = float(ToonStyle.SHADER_PARAMS["grass_field_fade_far"] if is_field else ToonStyle.SHADER_PARAMS["grass_fade_far"])
			var near_d: float = 120.0 if is_field else 240.0
			for mi_node: Node in root.get_children():
				if mi_node is MultiMeshInstance3D:
					var mmi: MultiMeshInstance3D = mi_node as MultiMeshInstance3D
					if mmi.multimesh == null:
						continue
					# 装饰双缓冲：只有激活缓冲参与视锥剔除/可见性，备用/正在上传的缓冲保持隐藏。
					if root == _decor_root and int(mmi.get_meta("decor_buf", 0)) != _decor_active_buf:
						mmi.visible = false
						continue
					var center_ws: Vector3 = mmi.global_transform * mmi.multimesh.get_aabb().get_center()
					var dist_c: float = cp.distance_to(center_ws)
					var radius: float = mmi.multimesh.get_aabb().get_longest_axis_size() * 0.5
					mmi.visible = dist_c - radius <= max_d and \
						(cam.is_position_in_frustum(center_ws) or dist_c < near_d + radius)
		for kind: String in _decor_mats:
			for dm: ShaderMaterial in [_decor_mats[kind] as ShaderMaterial, _decor_hull_mats[kind] as ShaderMaterial]:
				if dm != null:
					dm.set_shader_parameter("cam_pos", cp)
		if _grass_field_mat != null:
			_grass_field_mat.set_shader_parameter("cam_pos", cp)
		for r: Dictionary in _rings:
			for key: String in ["displace_mat", "cpu_mat"]:
				var m: ShaderMaterial = r.get(key) as ShaderMaterial
				if m != null:
					m.set_shader_parameter("cam_pos", cp)
					m.set_shader_parameter("time", now)
	if _terrain_mat != null:
		_terrain_mat.set_shader_parameter("time", now)
	for wm: ShaderMaterial in [_water_near_mat, _water_far_mat]:
		if wm != null:
			wm.set_shader_parameter("cam_pos", cam.global_position if cam != null else Vector3.ZERO)
			wm.set_shader_parameter("time", now)
	for kind: String in _decor_mats:
		var dm: ShaderMaterial = _decor_mats[kind] as ShaderMaterial
		var hm: ShaderMaterial = _decor_hull_mats[kind] as ShaderMaterial
		if dm != null:
			dm.set_shader_parameter("time", now)
		if hm != null:
			hm.set_shader_parameter("time", now)
	if _grass_field_mat != null:
		_grass_field_mat.set_shader_parameter("time", now)
	_update_height_lod()
	# 整批原子应用：结果先暂存，只有当"当前目标中心"的所有环都就绪，才一次性
	# 切换全部网格。这样任意时刻所有环中心严格一致、边界对齐，杜绝加载空带。
	# 过期结果（center 与 committed 不符）丢弃，recentre 会用新中心重提交。
	var changed: bool = false
	for i in range(_rings.size()):
		var r: Dictionary = _rings[i]
		var task: int = int(r["task"])
		if task < 0 or not WorkerThreadPool.is_task_completed(task):
			continue
		_result_lock.lock()
		_ensure_lock()
		var slot: Variant = _results.get(i)
		_results.erase(i)
		_result_lock.unlock()
		# 收尾必须 wait：只查 completed 而不 wait，任务头永远留在池子里，
		# 退出时节点已经 free，池子清尾就会踩到已释放的实例。
		WorkerThreadPool.wait_for_task_completion(task)
		r["task"] = -1
		if slot == null:
			continue
		var sd: Dictionary = slot as Dictionary
		if int(sd.get("epoch", -1)) != _ring_epoch:
			continue
		var cache: Dictionary = sd.get("cache", {})
		if cache.is_empty():
			continue
		var result_center: Vector2 = Vector2(float(cache["cx"]), float(cache["cz"]))
		if result_center.distance_to(_center_committed) < center_snap * 0.5:
			_pending_data[i] = sd

	# 所有环都空闲，且当前中心的整批结果齐全 → 原子切换。
	var all_idle: bool = true
	for i in range(_rings.size()):
		if int(_rings[i]["task"]) >= 0 or _rings[i].get("pending") != null:
			all_idle = false
			break
	if all_idle and _pending_data.size() > 0 and _pending_data.size() < _rings.size():
		# 非整批（旧档/旧中心残留）：清掉，recentre() 会按最新中心重新提交整批。
		_pending_data.clear()
	if all_idle and _pending_data.size() == _rings.size():
		var batch_ok: bool = true
		for i in range(_rings.size()):
			var ca: Dictionary = (_pending_data[i] as Dictionary).get("cache", {})
			var ctr: Vector2 = Vector2(float(ca["cx"]), float(ca["cz"]))
			if ctr.distance_to(_center_committed) >= center_snap * 0.5:
				batch_ok = false
				break
		if not batch_ok:
			_pending_data.clear()
		if batch_ok:
			var ta: int = Time.get_ticks_usec()
			_pa_tex_us = 0
			_pa_col_us = 0
			for i in range(_rings.size()):
				_apply_ring(i, _pending_data[i] as Dictionary)
			var tb: int = Time.get_ticks_usec()
			_pending_data.clear()
			changed = true
			_rebuild_depth_texture()
			var tc: int = Time.get_ticks_usec()
			_rebuild_decor(_center_committed.x, _center_committed.y)
			_rebuild_grass_field(_center_committed.x, _center_committed.y)
			var td: int = Time.get_ticks_usec()
			_retire_old_rings()
			_flush_pending_mode()
			var te: int = Time.get_ticks_usec()
			_apply_frame = Engine.get_process_frames()
			if profile_apply:
				print("WORLD_APPLY rings=%.1f (tex=%.1f col=%.1f) depth=%.1f decorfield=%.1f retire=%.1f total=%.1f" % [
					float(tb - ta) / 1000.0, float(_pa_tex_us) / 1000.0,
					float(_pa_col_us) / 1000.0, float(tc - tb) / 1000.0,
					float(td - tc) / 1000.0, float(te - td) / 1000.0,
					float(te - ta) / 1000.0])
	# 装饰节流重排（45m 一次；双缓冲上传期间不启动新任务；必须等高度环就绪）。
	if not is_nan(_center_committed.x) and not _decor_busy and grass_heights_ready():
		_rebuild_decor(_center_committed.x, _center_committed.y, _decor_force_pending)
	recentre()
	if changed:
		rings_updated.emit()


## 按相机【离地高度】而不是绝对海拔降档：走在 5000m 雪山上依然是近景档，
## 只有真正飞离地形时才把近环合并成粗网格。滞回区间防止阈值附近反复重建。
var _lod_check_ms: int = 0
## 最近一次整批切环发生在这帧（Engine.get_process_frames()）：草层据此错开整块上传，
## 避免切环 5ms 与 6MB 缓冲上传 5ms 叠在同一帧造成 20ms+ 的可见顿挫。
var _apply_frame: int = -1


## 高度档位检查：阈值是 700/1200/2800/4000m 的粗分档（带回差），
## 每 0.2s 查一次足够；原来每帧调解析 ground_height()（约 1.3ms/帧）。
func _update_height_lod() -> void:
	if not use_lod:
		return
	var now_ms: int = Time.get_ticks_msec()
	if now_ms - _lod_check_ms >= 200:
		_lod_check_ms = now_ms
		var cam: Camera3D = get_viewport().get_camera_3d()
		if cam != null:
			var cp: Vector3 = cam.global_position
			# 先用已生成地形网格的 O(1) 高度缓存（与渲染/碰撞面同源）；
			# 相机飞出 P0/P1 覆盖范围时再退回解析函数。
			var g: float = ring_height_at(cp.x, cp.z)
			if is_nan(g):
				g = ground_height(cp.x, cp.z)
			else:
				g = maxf(g, sea)
			var alt: float = cp.y - g
			var target: int = lod_mode
			if lod_mode == 0:
				if alt > alt_enter_mid:
					target = 1
			elif lod_mode == 1:
				if alt > alt_enter_high:
					target = 2
				elif alt < alt_exit_mid:
					target = 0
			else:
				if alt < alt_exit_high:
					target = 1
			if target != lod_mode:
				_pending_mode = target
	# 换档是否可执行每帧检查（纯字典查询，便宜）；实际切换要等所有环空闲。
	_flush_pending_mode()


func _can_switch_mode() -> bool:
	if not _retired_nodes.is_empty() or not _pending_data.is_empty():
		return false
	for r: Dictionary in _rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _flush_pending_mode() -> void:
	if _pending_mode < 0 or _pending_mode == lod_mode or not _can_switch_mode():
		return
	var m: int = _pending_mode
	_pending_mode = -1
	_set_ring_mode(m)


## 换档：重建全部环（数量都变了），旧任务用 epoch 作废。
## 地形纯函数不变，所以换档前后同坐标的高度/法线/颜色完全一致，
## 只是近处网格分辨率随视距下降 —— 性能与 z-fighting 同时受益。
func _set_ring_mode(new_mode: int) -> void:
	if new_mode == lod_mode or new_mode < 0 or new_mode > 2:
		return
	lod_mode = new_mode
	_ring_epoch += 1
	_generation += 1
	_cancel_pending_jobs()  # P1-1：换挡时旧 GPU job 作废
	_result_lock.lock()
	_results.clear()
	_result_lock.unlock()
	_pending_data.clear()
	_depth_rings.clear()

	# 旧环不能立刻删除：新档的全部环要等后台批次完成才上屏，
	# 期间直接删掉会在原 L0 位置露出空带，角色也可能掉进尚未生成的地形。
	# 先把旧节点留在场景里，等新批次就绪后再统一退场。
	for r: Dictionary in _rings:
		_retired_nodes.append(r["node"])
	_rings.clear()

	var defs: Array = _ring_defs()
	for i in range(defs.size()):
		var d: Array = defs[i]
		var node: MeshInstance3D = MeshInstance3D.new()
		node.name = "Ring_" + str(d[0])
		add_child(node)
		_rings.append({
			"node": node, "center": Vector2(NAN, NAN), "def": d,
			"task": -1, "result": null, "revision": 0, "pending": null,
			"want": Vector2(NAN, NAN),
			"cached": null, "cached_base": null,
		})
	_center_committed = Vector2(NAN, NAN)
	recentre(true)


## 新批次全部上屏后才释放旧环，避免换档过程中出现空带。
func _retire_old_rings() -> void:
	for node_v in _retired_nodes:
		var node: Node = node_v as Node
		if node == null or not is_instance_valid(node):
			continue
		for child in node.get_children():
			node.remove_child(child)
			child.queue_free()
		node.queue_free()
	_retired_nodes.clear()


## 后台线程：采样高度网格 → 顶点色 / 三角形索引 / 湖面片。
## 不触碰场景树，只返回纯数据（PackedArray），主线程再套到 MeshInstance3D。
func _build_ring_thread(payload: Dictionary) -> Dictionary:
	var index: int = int(payload["index"])
	var n: int = int(payload["n"])
	var half_span: float = float(payload["half_span"])
	var span: float = half_span * 2.0
	var p: Dictionary = payload["kernel_p"]
	var s: int = int(payload["seed"])
	var cx: float = float(payload["cx"])
	var cz: float = float(payload["cz"])
	var tier: int = int(payload["tier"])
	var r0: float = float(payload["r0"])
	var r1: float = float(payload["r1"])
	var next_step: float = float(payload.get("next_step", 0.0))
	var sea_level: float = float(payload["sea"])
	var hydro: bool = bool(payload["hydro"]) and bool(payload["use_hydro"])
	var use_lod_local: bool = bool(payload["use_lod"])
	var vex: float = float(payload["vex"])
	# 挡位派生常量的任务快照：即使主线程已切到新挡位，本任务仍按提交时的
	# 几何算完，保证法线/水系/海面间隙与同批次其它环严格一致。
	var g_step: float = float(payload.get("grad_step", 22.5))
	var h_edge: float = float(payload.get("hydro_edge", 1440.0))
	var h_fade: float = float(payload.get("hydro_fade", 360.0))
	var gap_r0: float = float(payload.get("gap_r0", 1440.0))
	var gap_r1: float = float(payload.get("gap_r1", 5760.0))

	var step_m: float = span / float(n - 1)
	var x0: float = cx - span * 0.5
	var z0: float = cz - span * 0.5

	var heights: Array = []
	heights.resize(n * n)
	var tvals: Array = []
	tvals.resize(n * n)
	var mvals: Array = []
	mvals.resize(n * n)
	var oceans: Array = []
	oceans.resize(n * n)
	var river_s: Array = []
	river_s.resize(n * n)
	for k in range(n * n):
		river_s[k] = 0.0
	var lakes: Dictionary = {}

	# 复用上一次生成中"世界坐标完全相同"的采样点。因为环带中心吸附到
	# step_m 网格，玩家跨一格时新旧网格只有边缘一列/行是新点，
	# 其余 ~90% 顶点直接命中缓存 —— 这是实时跟随的关键。
	var cached: Variant = payload.get("cached")
	var cache: Dictionary = {}
	if cached != null:
		cache = (cached as Dictionary).get("points", {})
	var cache_step: float = step_m
	var new_cache: Dictionary = {}

	# 法线基础高度查询用本环局部字典（无锁）。采样阶段先把本环所有格点的
	# 基础高度写入，P0(step=GRAD_STEP) 的邻居 100% 命中；远环邻居少量现场算。
	# 不复制全局缓存（那会随缓存增长越来越慢），跨环一致性由纯函数 + 统一
	# GRAD_STEP + 统一量化键保证：同坐标必得同高度，与缓存在哪个环无关。
	var local_base: Dictionary = {}
	var prev_base: Variant = payload.get("cached_base")
	if prev_base != null:
		local_base = (prev_base as Dictionary).duplicate()
	var reused: int = 0
	var computed: int = 0

	# GPU 烘焙数据（仅远环、无岛屿遮罩预设）。存在时整环高度与四个梯度邻居
	# 都已经由计算着色器算好，工作线程不再逐点 evaluate。
	var gpu_data: Variant = payload.get("gpu")
	var gd: Dictionary = {}
	var gh: PackedFloat32Array = PackedFloat32Array()
	var go: PackedByteArray = PackedByteArray()
	var gt: PackedFloat32Array = PackedFloat32Array()
	var gm: PackedFloat32Array = PackedFloat32Array()
	var ghxm: PackedFloat32Array = PackedFloat32Array()
	var ghxp: PackedFloat32Array = PackedFloat32Array()
	var ghzm: PackedFloat32Array = PackedFloat32Array()
	var ghzp: PackedFloat32Array = PackedFloat32Array()
	if gpu_data != null:
		gd = gpu_data as Dictionary
		gh = gd.get("h", PackedFloat32Array())
		go = gd.get("ocean", PackedByteArray())
		gt = gd.get("temp", PackedFloat32Array())
		gm = gd.get("moist", PackedFloat32Array())
		ghxm = gd.get("hxm", PackedFloat32Array())
		ghxp = gd.get("hxp", PackedFloat32Array())
		ghzm = gd.get("hzm", PackedFloat32Array())
		ghzp = gd.get("hzp", PackedFloat32Array())
		if gh.size() != n * n or ghxm.size() != n * n:
			gd = {}
	if not gd.is_empty():
		# 基础高度来自 GPU，但水系叠加仍在 CPU，且它占 P0 生成耗时的 ~83%。
		# 这里必须保留上一次的采样缓存：跨格移动时 ~90% 世界坐标不变，
		# 命中缓存即可跳过整套 D8 水系（实测冷 1068ms → 热 ~35ms）。
		# 之前这里误清空 cache，导致 GPU 化之后移动反而每次全量重算水系。
		pass

	for j in range(n):
		var wz: float = z0 + float(j) * step_m
		for i in range(n):
			var wx: float = x0 + float(i) * step_m
			var k: int = j * n + i
			var key: String = "%d|%d" % [roundi(wx * 10.0), roundi(wz * 10.0)]
			var rs: float = 0.0
			var lake_lvl: float = -1.0

			if cache.has(key):
				# 命中缓存时高度已经包含水系叠加，不能再叠一次。
				# 必须放在 GPU 分支之前：否则 GPU 化的环每次都走新计算，
				# 跨格移动时 90% 未变的水系点会被白白重算。
				var c: Array = cache[key]
				heights[k] = float(c[0]); oceans[k] = bool(c[1])
				tvals[k] = float(c[2]); mvals[k] = float(c[3])
				river_s[k] = float(c[4])
				if int(c[5]) >= 0:
					lakes[k] = float(c[5])
				new_cache[key] = c
				reused += 1
				continue
			elif not gd.is_empty():
				# 近环也走这里：GPU 产出的是 shape_base 之后、水系叠加之前的基础高度。
				heights[k] = float(gh[k])
				oceans[k] = go[k] != 0
				tvals[k] = float(gt[k])
				mvals[k] = float(gm[k])
				if local_base.size() < BASE_CACHE_MAX:
					local_base[key] = heights[k]
				computed += 1
			else:
				var e: Array = TerrainKernel.evaluate(s, wx / TerrainKernel.CELL_M,
						wz / TerrainKernel.CELL_M, p)
				var h0: float = float(e[0])
				var mask: float = TerrainParams.mask_at(s, wx / TerrainKernel.CELL_M,
						wz / TerrainKernel.CELL_M, str(payload["preset"]), p)
				heights[k] = TerrainParams.shape_base(h0, mask, sea_level)
				oceans[k] = bool(e[1])
				tvals[k] = float(e[2])
				mvals[k] = float(e[3])
				if local_base.size() < BASE_CACHE_MAX:
					local_base[key] = heights[k]
				computed += 1

			# 水系是唯一保留在 CPU 的地形叠加层：折扣 D8 / 找圈水位是
			# 跨格全局归约，不适合在每顶点独立的 compute invocation 里做。
			# 无论基础高度来自 GPU 还是 CPU，这里只做一次叠加。
			if hydro:
				var fade: float = clampf((h_edge - chebyshev(wx, wz, cx, cz)) / h_fade, 0.0, 1.0)
				if fade > 0.0:
					var h: float = float(heights[k])
					var base_h: float = h  # 叠加前基础高度，供 water_at 判海面
					var hx: float = wx / TerrainKernel.CELL_M
					var hz: float = wz / TerrainKernel.CELL_M
					# 一次算 Strength，下切和着色共用；基础高度直接传给 water_at，
					# 避免它再跑一遍完整内核判断海面。
					var st: float = TerrainFluvial.river_strength(s, hx, hz, p)
					var hc: float = TerrainFluvial.carved_height(s, hx, hz, h, p, st)
					h = lerpf(h, hc, fade)
					rs = st * fade
					var w: Array = TerrainFluvial.water_at(s, hx, hz, p, base_h)
					if not is_nan(float(w[0])) and int(w[1]) == TerrainFluvial.KIND_LAKE:
						lakes[k] = float(w[0])
						lake_lvl = float(w[0])
					heights[k] = h
			river_s[k] = rs
			new_cache[key] = [heights[k], oceans[k], tvals[k], mvals[k], rs, lake_lvl]

	# T-junction 消除提前到【基础高度】层：共边半径处 sea_gap_at 是常数，
	# 所以把高度吸附成直线后，渲染/碰撞/顶点位移三条路径共享同一条边界线。
	if next_step > 0.0:
		var ratio: int = roundi(next_step / step_m)
		if ratio > 1 and (n - 1) % ratio == 0:
			_snap_float_edge(heights, 0, 1, n, ratio)
			_snap_float_edge(heights, (n - 1) * n, 1, n, ratio)
			_snap_float_edge(heights, 0, n, n, ratio)
			_snap_float_edge(heights, n - 1, n, n, ratio)

	var verts: PackedVector3Array = PackedVector3Array()
	# 碰撞顶点用【未下移】的真实高度：渲染侧水下顶点为消除 z-fighting 整体下沉，
	# 但物理/角色落地必须踩在真实地形上（海面区域由海面碰撞盒接管）。
	var cverts: PackedVector3Array = PackedVector3Array()
	var cols: PackedColorArray = PackedColorArray()
	var norms: PackedVector3Array = PackedVector3Array()
	# 顶点位移用：每顶点 (基础高度, ocean, gx, gz) + 未烘焙 Lambert 的原始颜色。
	var disp: PackedFloat32Array = PackedFloat32Array()
	var disp_col: PackedFloat32Array = PackedFloat32Array()
	verts.resize(n * n)
	cverts.resize(n * n)
	cols.resize(n * n)
	norms.resize(n * n)
	disp.resize(n * n * 4)
	disp_col.resize(n * n * 4)
	for j in range(n):
		for i in range(n):
			var k: int = j * n + i
			var wx: float = x0 + float(i) * step_m
			var wz: float = z0 + float(j) * step_m
			var ry: float = float(heights[k]) * vex
			# 水陆判定补高度：ocean 标记只来自大陆场 c<0，c>=0 但 h<=sea 的近岸/浅水格
			# 若当陆地渲染，会以 h*vex 露出视觉海面(sea-SEA_DROP)形成"海边凸起"，
			# 且着成陆地群系色。这里统一把 h<=sea 的顶点按海底处理（下沉 + 海洋色）。
			var wet: bool = bool(oceans[k]) or float(heights[k]) <= sea
			# 水下顶点与视觉海面做深度分离。间隙按半径连续变化：近景 4.2m
			# （要压过远海面下沉 + 近景波浪谷，浅滩地形才不会从水面露出）
			# （浅滩真实起伏保留），远环升到 40m（根治高空 grazing z-fighting）。
			# 起伏完全保留（不是压平成同一高度）；陆地顶点(wet=false)不动。
			# 同世界坐标的间隙由纯函数给出，共边两环取值相同 → 接缝仍为 0。
			if wet:
				# 关键：以海平面为上限再下沉。kernel 的 ocean(c<0) 与高度并不同步，
				# 近岸会出现 ocean=true 但 h=+0.1~+数米的格；只减 gap 仍会露出水面，
				# 被着色成海洋蓝色/陆地群系色 → 海上"凸起"。
				ry = minf(ry, sea) - sea_gap_at(wx, wz, cx, cz, gap_r0, gap_r1)
			verts[k] = Vector3(wx, ry, wz)
			cverts[k] = Vector3(wx, float(heights[k]) * vex, wz)
			# 法线与坡度统一用 GRAD_STEP + 共享基础高度缓存，而不是各环自身的
			# step_m 邻居。step_m 跨环不同（22.5/180/720...），共边处同一坐标
			# 会算出不同梯度 → 顶点色和 Lambert 明暗出现可见接缝。
			# 用全局步长后：同世界坐标 → 同四个邻居高度 → 同法线，接缝消失。
			var pname: String = str(payload["preset"])
			var hxm: float
			var hxp: float
			var hzm: float
			var hzp: float
			if not gd.is_empty():
				# GPU 烘焙已按 GRAD_STEP 取好四个基础高度，无需 CPU evaluate。
				hxm = float(ghxm[k]); hxp = float(ghxp[k])
				hzm = float(ghzm[k]); hzp = float(ghzp[k])
			else:
				hxm = TerrainWorld._base_height_at(s, wx - g_step, wz, p, sea_level, pname, local_base)
				hxp = TerrainWorld._base_height_at(s, wx + g_step, wz, p, sea_level, pname, local_base)
				hzm = TerrainWorld._base_height_at(s, wx, wz - g_step, p, sea_level, pname, local_base)
				hzp = TerrainWorld._base_height_at(s, wx, wz + g_step, p, sea_level, pname, local_base)
			var gx: float = (hxp - hxm) * vex / (2.0 * g_step)
			var gz: float = (hzp - hzm) * vex / (2.0 * g_step)
			var dp: int = k * 4
			disp[dp] = float(heights[k])
			disp[dp + 1] = 1.0 if wet else 0.0
			disp[dp + 2] = gx
			disp[dp + 3] = gz
			norms[k] = Vector3(-gx, 1.0, -gz).normalized()
			var slope01: float = _slope_from_grad(gx, gz)
			var wts: Dictionary
			if wet:
				wts = {"ocean": 1.0}
			else:
				wts = TerrainKernel.biome_weights(tvals[k], mvals[k], 0.0, 0.0,
						0.0, 0.0, float(heights[k]), slope01, p)
			var col: Color = TerrainKernel.blend_biome(wts)
			var rs: float = float(river_s[k])
			if rs > 0.02:
				col = col.lerp(Color(0.27, 0.59, 0.80), clampf(rs * 1.1, 0.0, 0.7))
			# 风格化：rgb 保留原始群系色（供低频色调偏移用），a 存主导群系 id。
			# 明暗不再烘焙成"变暗"——由卡通着色器按色板查表决定。
			var biome_id: int = 0
			var best_w: float = -1.0
			for key in wts.keys():
				var wv: float = float(wts[key])
				if wv > best_w:
					best_w = wv
					biome_id = TerrainParams.mat_id(str(key))
			if wet:
				biome_id = 0
			var bidf: float = float(biome_id)
			disp_col[dp] = col.r
			disp_col[dp + 1] = col.g
			disp_col[dp + 2] = col.b
			disp_col[dp + 3] = bidf
			# 不再按 tier 改颜色：群系颜色与高度一样是全域纯函数，
			# 相邻环同坐标必须同色，否则边界会出现肉眼可见的色带接缝。
			cols[k] = Color(col.r, col.g, col.b, bidf)

	# T-junction 已在 heights 层吸附；verts/cverts/disp 都由同一份高度派生，
	# 三条路径在共边上自动共线，无需再各自吸附一次。

	var idx: PackedInt32Array = PackedInt32Array()
	# 方形 Chebyshev 裁切 + 严格边界对接：相邻环在边界上共边，
	# 不存在重叠面，也不存在空洞。ring defs 的 r0/r1 都是 step 的整数倍，
	# 所以格心恰好落在边界两侧，不会切出半格造成缝隙。
	var band: float = r1
	var inner: float = r0
	for j in range(n - 1):
		for i in range(n - 1):
			var mx: float = x0 + (float(i) + 0.5) * step_m
			var mz: float = z0 + (float(j) + 0.5) * step_m
			var dist: float = chebyshev(mx, mz, cx, cz)
			if dist < inner or dist >= band:
				continue
			var a: int = j * n + i
			var b: int = j * n + i + 1
			var c2: int = (j + 1) * n + i + 1
			var d: int = (j + 1) * n + i
			if (i + j) % 2 == 0:
				idx.append(a); idx.append(b); idx.append(c2)
				idx.append(a); idx.append(c2); idx.append(d)
			else:
				idx.append(a); idx.append(b); idx.append(d)
				idx.append(b); idx.append(c2); idx.append(d)

	# 湖面四边形（仅内环、仅标记了 lake 的格）
	var wverts: PackedVector3Array = PackedVector3Array()
	var widx: PackedInt32Array = PackedInt32Array()
	var first: bool = true
	for j in range(n - 1):
		for i in range(n - 1):
			var k: int = j * n + i
			if not lakes.has(k):
				continue
			var lv: float = float(lakes[k]) * vex + 0.4
			var base_idx: int = wverts.size()
			wverts.append(Vector3(x0 + float(i) * step_m, lv, z0 + float(j) * step_m))
			wverts.append(Vector3(x0 + float(i + 1) * step_m, lv, z0 + float(j) * step_m))
			wverts.append(Vector3(x0 + float(i + 1) * step_m, lv, z0 + float(j + 1) * step_m))
			wverts.append(Vector3(x0 + float(i) * step_m, lv, z0 + float(j + 1) * step_m))
			widx.append(base_idx); widx.append(base_idx + 1); widx.append(base_idx + 2)
			widx.append(base_idx); widx.append(base_idx + 2); widx.append(base_idx + 3)
			first = false

	# 碰撞面用【真实高度】cverts（而非下移后的渲染顶点 verts）：
	# 水体渲染顶点为消除 z-fighting 下沉了 sea_gap_at()，但角色物理必须
	# 踩在真实地形上；三角形拓扑(idx)与渲染完全一致，只在 Y 上保留真实值。
	var faces: PackedVector3Array = PackedVector3Array()
	faces.resize(idx.size())
	for t in range(idx.size()):
		faces[t] = cverts[idx[t]]

	# 顶点位移路径：环节点平移到中心，碰撞/湖面坐标必须改为局部坐标。
	var lfaces: PackedVector3Array = PackedVector3Array()
	lfaces.resize(idx.size())
	for t in range(idx.size()):
		var f: Vector3 = faces[t]
		lfaces[t] = Vector3(f.x - cx, f.y, f.z - cz)
	var lwverts: PackedVector3Array = PackedVector3Array()
	lwverts.resize(wverts.size())
	for t in range(wverts.size()):
		var wv: Vector3 = wverts[t]
		lwverts[t] = Vector3(wv.x - cx, wv.y, wv.z - cz)

	# 限制法线缓存大小，避免随玩家移动无限增长。
	if local_base.size() > BASE_CACHE_MAX:
		local_base.clear()
	return {
		"index": index, "epoch": int(payload.get("epoch", -1)),
		"verts": verts, "cols": cols, "norms": norms,
		"disp": disp, "disp_col": disp_col,
		"idx": idx, "wverts": wverts, "widx": widx, "faces": faces,
		"lfaces": lfaces, "lwverts": lwverts,
		"cache": {"cx": cx, "cz": cz, "points": new_cache},
		"cached_base": local_base,
		"reused": reused, "computed": computed,
	}


## Chebyshev 距离（方形环的半径）：max(|dx|,|dz|)。
static func chebyshev(x: float, z: float, cx: float, cz: float) -> float:
	return maxf(absf(x - cx), absf(z - cz))


## 基础高度：shape_base 之后、未叠河网的纯函数结果，键是量化世界坐标。
## 法线/坡度对所有环都用这个函数按 GRAD_STEP 取四个邻居 —— 同坐标必然
## 得到同一梯度，共边处法线严格一致，消除明暗/颜色接缝。
## 纯静态函数，后台线程安全；local 是本环私有的查询缓存。
static func _base_height_at(s: int, wx: float, wz: float, p: Dictionary,
		sea_level: float, preset_name: String, local: Dictionary) -> float:
	var key: String = "%d|%d" % [roundi(wx * 10.0), roundi(wz * 10.0)]
	# 只查线程局部缓存（无锁）。全局共享仅在每个环开始时快照一次、结束合并一次，
	# 避免 3 个工作线程对每顶点 4 次查询抢同一把 Mutex 拖慢冷启动。
	var hit: Variant = local.get(key)
	if hit != null:
		return float(hit)
	var x: float = wx / TerrainKernel.CELL_M
	var z: float = wz / TerrainKernel.CELL_M
	var e: Array = TerrainKernel.evaluate(s, x, z, p)
	var h: float = TerrainParams.shape_base(float(e[0]),
			TerrainParams.mask_at(s, x, z, preset_name, p), sea_level)
	if local.size() < BASE_CACHE_MAX:
		local[key] = h
	return h


static func _slope_from_grad(gx: float, gz: float) -> float:
	var ny: float = 1.0 / sqrt(1.0 + gx * gx + gz * gz)
	return 1.0 - ny


## 与 _snap_edge 同理，但直接吸附基础高度数组。共边处 sea_gap_at 为常数，
## 所以先吸附高度再派生渲染/碰撞/纹理，三条路径共用同一条边界直线。
static func _snap_float_edge(hs: Array, base: int, stride: int,
		count: int, ratio: int) -> void:
	for k in range(count):
		if k % ratio == 0:
			continue
		var a: int = (k / ratio) * ratio
		var b: int = mini(a + ratio, count - 1)
		var t: float = float(k - a) / float(b - a)
		var vi: int = base + k * stride
		var va: int = base + a * stride
		var vb: int = base + b * stride
		hs[vi] = lerpf(float(hs[va]), float(hs[vb]), t)


## T-junction 边界吸附：把一条边（base + k*stride, k=0..count-1）上
## 非锚点的顶点高度设为相邻锚点的线性插值。锚点间隔 ratio 个顶点，
## 恰好等于粗环的 step/本环 step，因此这些插值点正好落在粗环边界
## 那条直线上 —— 两环共用同一条边界线，从根上消除楔形裂隙。
static func _snap_edge(verts: PackedVector3Array, base: int, stride: int,
		count: int, ratio: int) -> void:
	for k in range(count):
		if k % ratio == 0:
			continue  # 锚点：与粗环顶点重合，保持真实高度
		var a: int = (k / ratio) * ratio
		var b: int = mini(a + ratio, count - 1)
		var t: float = float(k - a) / float(b - a)
		var vi: int = base + k * stride
		var va: int = base + a * stride
		var vb: int = base + b * stride
		var v: Vector3 = verts[vi]
		v.y = lerpf(verts[va].y, verts[vb].y, t)
		verts[vi] = v


## P1-3：原地复用 ImageTexture。7 环 × 2 张（data/color）在 recentre 时
## 反复 create_from_image 会重建 GPU 纹理对象、打断 shader 绑定并制造主线程尖峰；
## 尺寸一致时只上传新像素，纹理 RID 与绑定保持不变。
static func _make_tex_f32(values: PackedFloat32Array, n: int,
		reuse: ImageTexture = null) -> ImageTexture:
	var img: Image = Image.create_from_data(n, n, false, Image.FORMAT_RGBAF,
			values.to_byte_array())
	if reuse != null and reuse.get_width() == n \
			and reuse.get_height() == n:
		reuse.update(img)
		return reuse
	return ImageTexture.create_from_image(img)


## 静态网格：只建一次，之后每次换中心只更新纹理和节点位置。
func _build_displace_mesh(d: Array) -> ArrayMesh:
	var n: int = int(d[2])
	var half_span: float = float(d[1])
	var step_m: float = half_span * 2.0 / float(n - 1)
	var verts: PackedVector3Array = PackedVector3Array()
	var uvs: PackedVector2Array = PackedVector2Array()
	verts.resize(n * n)
	uvs.resize(n * n)
	for j in range(n):
		for i in range(n):
			var k: int = j * n + i
			verts[k] = Vector3((float(i) - float(n - 1) * 0.5) * step_m, 0.0,
					(float(j) - float(n - 1) * 0.5) * step_m)
			uvs[k] = Vector2((float(i) + 0.5) / float(n), (float(j) + 0.5) / float(n))
	var idx: PackedInt32Array = PackedInt32Array()
	for j in range(n - 1):
		for i in range(n - 1):
			var mx: float = (float(i) - float(n - 1) * 0.5 + 0.5) * step_m
			var mz: float = (float(j) - float(n - 1) * 0.5 + 0.5) * step_m
			var dist: float = maxf(absf(mx), absf(mz))
			if dist < float(d[4]) or dist >= float(d[5]):
				continue
			var a: int = j * n + i
			var b: int = j * n + i + 1
			var c2: int = (j + 1) * n + i + 1
			var dd: int = (j + 1) * n + i
			if (i + j) % 2 == 0:
				idx.append(a); idx.append(b); idx.append(c2)
				idx.append(a); idx.append(c2); idx.append(dd)
			else:
				idx.append(a); idx.append(b); idx.append(dd)
				idx.append(b); idx.append(c2); idx.append(dd)
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## 位移网格的包围盒必须覆盖着色器位移后的真实高度，否则 Godot 会拿 y=0 的
## 扁平 AABB 做视锥剔除：相机抬头时近环整块消失（即使数据早已生成完毕）。
## data_tex.r 是未乘 vex 的基础高度；ocean 顶点再下移最多 SEA_GAP_FAR。
static func _update_displace_aabb(mesh: ArrayMesh, disp: PackedFloat32Array, d: Array, vex: float) -> void:
	var n: int = int(d[2])
	var half_span: float = float(d[1])
	var step_m: float = half_span * 2.0 / float(n - 1)
	var lo: float = INF
	var hi: float = -INF
	for k in range(n * n):
		var h: float = disp[k * 4] * vex
		if is_nan(h) or is_inf(h):
			continue
		lo = minf(lo, h - SEA_GAP_FAR)
		hi = maxf(hi, h)
	if is_inf(lo) or is_inf(hi):
		lo = -100000.0
		hi = 100000.0
	var margin: float = step_m * 2.0 + 64.0
	mesh.set_custom_aabb(AABB(
		Vector3(-half_span - margin, lo - margin, -half_span - margin),
		Vector3(2.0 * (half_span + margin), hi - lo + 2.0 * margin,
				2.0 * (half_span + margin))))


func _apply_ring(index: int, data: Dictionary) -> void:
	var _t_a: int = Time.get_ticks_usec() if profile_apply else 0
	var r: Dictionary = _rings[index]
	var node: MeshInstance3D = r["node"]
	# 网格真正上屏时才切换中心，与渲染状态保持一致。
	var cache: Dictionary = data.get("cache")
	if not cache.is_empty():
		r["center"] = Vector2(float(cache["cx"]), float(cache["cz"]))
	var cx: float = float(cache["cx"])
	var cz: float = float(cache["cz"])
	# 保存本次采样缓存，供下一次中心移动时复用重叠顶点。
	r["cached"] = data.get("cache")
	r["cached_base"] = data.get("cached_base")
	_last_reused = int(data.get("reused", 0))
	_last_computed = int(data.get("computed", 0))

	# 近两环的高度快照供卡通水面烘焙海底深度纹理（96×96 插值，不重跑地形）。
	if index <= 1:
		var dd: PackedFloat32Array = data.get("disp", PackedFloat32Array())
		var nn: int = int(r["def"][2])
		var hs: PackedFloat32Array = PackedFloat32Array()
		hs.resize(nn * nn)
		for k in range(nn * nn):
			hs[k] = float(dd[k * 4])
		_depth_rings[index] = {
			"cx": cx, "cz": cz, "half": float(r["def"][1]),
			"n": nn, "h": hs,
		}

	# 顶点位移：静态网格 + 纹理，每帧只换纹理与节点位置，不再重建 ArrayMesh。
	var use_disp: bool = (use_gpu_displacement and _displace_shader != null
			and TerrainGPUBaker.available() and data.has("disp"))
	if use_disp:
		var mat: ShaderMaterial = r.get("displace_mat") as ShaderMaterial
		if mat == null:
			mat = ShaderMaterial.new()
			mat.shader = _displace_shader
			r["displace_mat"] = mat
		_apply_ring_style(mat, index)
		# P1-3：每环两张纹理原地更新，跨格 recentre 不再重新分配 14 个纹理对象。
		var data_tex: ImageTexture = _make_tex_f32(data["disp"],
				int(r["def"][2]), r.get("data_tex") as ImageTexture)
		r["data_tex"] = data_tex
		mat.set_shader_parameter("data_tex", data_tex)
		var color_tex: ImageTexture = _make_tex_f32(data["disp_col"],
				int(r["def"][2]), r.get("color_tex") as ImageTexture)
		r["color_tex"] = color_tex
		mat.set_shader_parameter("color_tex", color_tex)
		mat.set_shader_parameter("vex", vertical_exaggeration)
		mat.set_shader_parameter("gap_near", SEA_GAP_NEAR)
		mat.set_shader_parameter("gap_far", SEA_GAP_FAR)
		mat.set_shader_parameter("gap_r0", sea_gap_r0)
		mat.set_shader_parameter("gap_r1", sea_gap_r1)
		var dmesh: ArrayMesh = r.get("displace_mesh") as ArrayMesh
		if dmesh == null:
			dmesh = _build_displace_mesh(r["def"])
			r["displace_mesh"] = dmesh
		# 静态网格顶点全在 y=0，引擎默认 AABB 是一张扁平矩形；顶点着色器把地形
		# 抬到数百米后，相机一抬头真实地形就落在 AABB 之外被整体视锥剔除 ——
		# 表现就是"地形已经生成好，但抬头就没了"。每次换纹理同步刷新真实包围盒。
		_update_displace_aabb(dmesh, data["disp"], r["def"], vertical_exaggeration)
		node.mesh = dmesh
		node.material_override = mat
		node.position = Vector3(cx, 0.0, cz)
	else:
		node.position = Vector3.ZERO
		var mesh: ArrayMesh = ArrayMesh.new()
		var arrays: Array = []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = data["verts"]
		arrays[Mesh.ARRAY_COLOR] = data["cols"]
		arrays[Mesh.ARRAY_NORMAL] = data["norms"]
		arrays[Mesh.ARRAY_INDEX] = data["idx"]
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		node.mesh = mesh
		var cmat: ShaderMaterial = r.get("cpu_mat") as ShaderMaterial
		if cmat == null:
			cmat = ShaderMaterial.new()
			cmat.shader = _toon_cpu_shader
			r["cpu_mat"] = cmat
		_apply_ring_style(cmat, index)
		node.material_override = cmat

	# 场景树里的海面是最高优先级，先放好位置再处理近环碰撞。
	# 只给 P0/L0/L1 建碰撞：远处环带单个三角面跨度数公里，
	# 加入物理既无行走意义也会拖慢 broadphase。
	if int(r["def"][3]) > 2:
		if profile_apply:
			_pa_tex_us += Time.get_ticks_usec() - _t_a
		_generation_count += 1
		return
	var _t_b: int = Time.get_ticks_usec() if profile_apply else 0
	if profile_apply:
		_pa_tex_us += _t_b - _t_a

	# 每环一个静态刚体，碰撞面 = 渲染面。角色由 move_and_slide 在真实
	# 三角形上行走，陡坡也能爬；湖面 / 海面另用水平碰撞面。
	var body: StaticBody3D = node.get_node_or_null("Collision") as StaticBody3D
	if body == null:
		body = StaticBody3D.new()
		body.name = "Collision"
		node.add_child(body)
	var cs: CollisionShape3D = body.get_node_or_null("Shape") as CollisionShape3D
	if cs == null:
		cs = CollisionShape3D.new()
		cs.name = "Shape"
		body.add_child(cs)
	# 原地复用同一个 ConcavePolygonShape3D：每 0.4~0.9s 跨格都新建形状对象
	# 会重新分配 + 通知物理服务器换 shape（实测 3 环共约 4ms 主线程）。
	var concave: ConcavePolygonShape3D = cs.shape as ConcavePolygonShape3D
	if concave == null:
		concave = ConcavePolygonShape3D.new()
		concave.backface_collision = true
		cs.shape = concave
	concave.set_faces(data["lfaces"] if use_disp else data["faces"])

	var wnode: MeshInstance3D = node.get_node_or_null("LakeSurface") as MeshInstance3D
	if wnode == null:
		wnode = MeshInstance3D.new()
		wnode.name = "LakeSurface"
		node.add_child(wnode)
		wnode.material_override = _water_near_mat
		wnode.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var wv: PackedVector3Array = data["lwverts"] if use_disp else data["wverts"]
	if wv.is_empty():
		wnode.mesh = null
	else:
		var wmesh: ArrayMesh = ArrayMesh.new()
		var wa: Array = []
		wa.resize(Mesh.ARRAY_MAX)
		wa[Mesh.ARRAY_VERTEX] = wv
		wa[Mesh.ARRAY_INDEX] = data["widx"]
		wmesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, wa)
		wnode.mesh = wmesh

	if profile_apply:
		_pa_col_us += Time.get_ticks_usec() - _t_b
	_generation_count += 1


## 玩家脚下高度（米）：走纯函数快路径，不做网格采样，
## 所以任意坐标、任意时刻都精确一致，且不需要碰撞网格。
func ground_height(wx: float, wz: float) -> float:
	var x: float = wx / TerrainKernel.CELL_M
	var z: float = wz / TerrainKernel.CELL_M
	var e: Array = TerrainKernel.evaluate(seed, x, z, kernel_p)
	var h: float = float(e[0])
	var mask: float = TerrainParams.mask_at(seed, x, z, preset, kernel_p)
	h = TerrainParams.shape_base(h, mask, sea)
	if use_hydro and float(e[0]) > sea + 5.0:
		h = TerrainFluvial.carved_height(seed, x, z, h, kernel_p)
	# 水面：海面 / 湖面是绝对高度，不随垂直夸张缩放。
	if h < sea:
		return sea
	if use_hydro:
		var w: Array = TerrainFluvial.water_at(seed, x, z, kernel_p)
		var lvl: float = float(w[0])
		if not is_nan(lvl) and h < lvl:
			return lvl * vertical_exaggeration
	# 地形高度必须与网格顶点一致地乘垂直夸张，否则角色会陷地/浮空。
	return h * vertical_exaggeration


func ring_status() -> String:
	var out: Array = []
	for r in _rings:
		var d: Array = r["def"]
		var busy: String = "生成中" if int(r["task"]) >= 0 else "就绪"
		out.append("%s:%s" % [str(d[0]), busy])
	return " ".join(out)


func stats() -> Dictionary:
	return {
		"seed": seed, "preset": preset,
		"center_m": Vector2(center.x, center.y),
		"center_cell": Vector2(center.x / TerrainKernel.CELL_M,
				center.y / TerrainKernel.CELL_M),
		"sea": sea, "rings": _rings.size(),
		"lod_mode": lod_mode,
		"lod_mode_name": ["近景", "中空", "高空"][lod_mode],
		"generated": _generation_count,
		"reused": _last_reused, "computed": _last_computed,
		"grass_field": _last_grass_field_count,
		"hydro": use_hydro, "lod": use_lod,
		"gpu": TerrainGPUBaker.available(),
		"displacement": use_gpu_displacement and _displace_shader != null and TerrainGPUBaker.available(),
		"gpu_error": TerrainGPUBaker.last_error(),
		"profile_id": profile_id,
		"profile_name": str(_profile.get("name", profile_id)),
		"profile_summary": TerrainLODProfile.summary(_profile),
		"profile_ids": TerrainLODProfile.ids(),
		"p0_step": grad_step,
	}
