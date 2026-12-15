extends Node3D
## 高密度草海：泊松/抖动格撒点 + 运行时高度·密度场 + 四层 LOD + 缓存/并行上传。
##
## 参考（已读源码）：javimosch/opengrass MIT
## - world-snapped tiles、LOD_FRACTIONS 前缀点集避免跳变
## - 密度图红通道 + step(hash,m) 随机剔除、heightmap 红通道双线性取高
## - INSTANCE_CUSTOM 打包逐株相位 / 世界坐标
##
## P9 五项增强：
##  1) 缓存：cell 点集 + 每 cell 每 tier 已打包实例 + 稳定 slot 表 + LRU；移动只上传变化槽位。
##  2) 并行：WorkerThreadPool 组任务按 worker 分片生成新 cell，互不写共享容器。
##  3) 远景 LOD：新增 tier3 大贴片（带 NORMAL + 程序化法线贴图），法线参与卡通光照。
##  4) 高度图耦合：密度/草高乘 terrain 坡度·湿度·海拔因子（与 seed/vex/preset 绑定）。
##  5) 飓风：grass_wind.gdshader 的偶发低频包络 + 行进波前（见 apply_theme 参数注入）。

const GrassBladeMesh := preload("res://scripts/GrassBladeMesh.gd")
const ToonStyle := preload("res://scripts/ToonStyle.gd")
const CoverageField := preload("res://scripts/CoverageField.gd")
const PATTERN_PATH := "res://assets/grass_poisson_8m.bin"
const CHUNK_PATH := "res://assets/grass_chunks_8m.bin"
const SHADER_PATH := "res://shaders/grass_wind.gdshader"
const FLOATS_PER: int = 16  # xaxis3 yaxis3 zaxis3 origin3 + phase, tint, wx, wz
const TIER_COUNT: int = 4
## B2：一个量化块（8 cell = 64m）切成 12 个格间距，保持原密度格 65×65 的采样粒度，
## 同时保证新旧格在重叠区逐点对齐（64m = 12 × 5.333m）。
const GRID_LATTICE_PER_QUANT: int = 12
## 阶段 3：解析配额。40×40 均匀网格作位置骨架，第 k 株只由 (cell, k) 决定，
## tier 不进入位置 hash；四档共用同一序列，按 stride 1/2/10/30 取子集。
const QUOTA_GRID: int = 40
const MAX_PER_CELL: int = 1600
const QUOTA_STEPS: Array[int] = [1, 2, 10, 30]
const QUOTA_PERM_COUNT: int = 4
## P10：tier0 显卡常驻环带。默认参数下 tier0 = 相机所在格 ±2 格（5×5=25 格），
## 每格固定 1600 席位（= MAX_PER_CELL），整池 40000 实例启动上传一次、之后不再写。
const GPU_RING_RADIUS: int = 2
const GPU_RING_SIDE: int = 5
const GPU_RING_CELLS: int = 25
const GPU_RING_POOL: int = 40000
## 密度线程预取半径（格，Chebyshev）：相机跨 1 格后新环带的格都已提前算好。
const GPU_PREFETCH: int = 4

@export var density_map: Texture2D
@export var height_map: Texture2D
@export var terrain_rect: Rect2 = Rect2(-128.0, -128.0, 256.0, 256.0)
@export var tile_size: float = 8.0
@export var radius: float = 104.0
@export var density: float = 800.0
@export var lod_near: float = 15.0
@export var lod_mid: float = 40.0
@export var lod_far: float = 78.0      # P9：tier2 卡片的远界，之外走 tier3 法线贴片
@export var height_scale: float = 87.12
@export var base_height: float = 579.77
@export var max_tier0: int = 520000
@export var max_tier1: int = 720000
@export var max_tier2: int = 120000
@export var max_tier3: int = 60000
@export var seed: int = 1337

# 风场与光照（Inspector 可调）
@export var wind_direction: Vector3 = Vector3(0.82, -0.15, 0.55)
@export var wind_strength: float = 0.44
@export var gust_wavelength: float = 15.0
@export var gust_speed: float = 1.6
@export var jitter_speed: float = 15.0
@export var wind_enabled: bool = true
@export var sun_dir: Vector3 = Vector3(-0.6, 0.5, -0.62)

# P9：飓风与缓存/并行开关
@export var hurricane_enabled: bool = true
@export var height_coupling: bool = true
@export var worker_count: int = 4
@export_range(2, 32) var grid_quant_cells: int = 8   # 高度/密度格按 8×8m 量化才重建
@export var cache_max_cells: int = 1600
## 每帧给「整块 buffer 提交」的时间预算（µs）。一次提交是一整档的 memcpy，
## 所以这里不是「搬多少株」的上限，而是「这一帧最多提交几档」的闸门。
@export var flush_budget_us: int = 6000
## 每帧给「重建收尾合并」的时间预算（µs）。合并要逐格分配槽位 + 把 pack 转置写进
## 整块缓冲，一轮 55k 株本来一次吃掉 120~160ms（每 0.5s 卡一下）。拆成每帧 4ms
## 之后，同样的活摊到二三十帧里做完，画面不再定住。
@export var merge_budget_us: int = 4000
## 每帧给「归还槽位」的时间预算（µs）。42m/s 一轮要还 5.5 万株、纯清零约 30~40ms，
## 分帧做（藏在等网格线程的空档里），一次不超过这个数就不掉帧。
@export var release_budget_us: int = 3000

# 剔除
@export var frustum_cull: bool = true
@export var frustum_padding: float = 1.35
@export var cull_rotation_deg: float = 14.0
@export var cull_sides: bool = false
@export var decimation_mode: int = 0

@export_range(0.05, 1.0, 0.05) var preview_density: float = 1.0
@export var use_l1_blade: bool = true
## 阶段 3 A/B：true=CoverageField 解析配额；false=旧的逐点密度拒绝（保留作对照）。
@export var quota_mode: bool = true

# ---- 近景急件通道 -------------------------------------------------------
# 整轮重建要 300~400ms，跑起来时中心会落后 3~7 格，脚下那格可能压根没被分到
# 清晰档（tier0），或者分了却排在几万槽位的队尾。急件通道只干一件事：
# 相机跨一格就立刻把「脚下一圈」补齐并排到上传队首，不等整轮。
@export var near_fastlane: bool = true
## 急件半径（米，Chebyshev）。默认与 lod_near 相同，于是急件集合 == 清晰档集合。
@export var near_radius_m: float = 15.0
## P10：tier0 由显卡常驻环带渲染（5×5 格固定实例池 + 高度/密度纹理，顶点着色器现算）。
## 诊断可传 `-- --gpu-tier0=0` 切回旧 CPU 近景层做 A/B 对照。
@export var gpu_tier0: bool = true
## 诊断用：true 时在 _process 里给各段计时，写进 _prof_sections（默认关，无开销）。
@export var profile_sections: bool = false
var _prof_sections: PackedInt32Array = PackedInt32Array()

# 运行时注入
var world: TerrainWorld = null
var runtime_mode: bool = false
var _rt_center: Vector2i = Vector2i(99999, 99999)
var _rt_quant: Vector2i = Vector2i(99999, 99999)
var _rt_rect: Rect2 = Rect2()
var _grid_dirty: bool = true
## B2：运行时格改成 4m 世界格（tile_size/2），64m 量化步长正好是 16 个格间距。
## 中心跨量化块时新旧格在重叠区逐点对齐，只需重算进入的边条，并可复用重叠区打包。
var _grid_step_m: float = 0.0
var _grid_n: int = 0
var _grid_prev_rect: Rect2 = Rect2()
var _grid_prev_n: int = 0
var _grid_safe_rect: Rect2 = Rect2()
var _hg_prev: PackedFloat32Array = PackedFloat32Array()
var _rd_prev: PackedFloat32Array = PackedFloat32Array()
var _rg_prev: PackedFloat32Array = PackedFloat32Array()

var _pattern: PackedVector2Array = PackedVector2Array()
var _chunk_offsets: PackedInt32Array = PackedInt32Array()
var _chunk_nx: int = 0
var _chunk_ny: int = 0
var _chunk_xmin: int = 0
var _chunk_ymin: int = 0
var _mm: Array[MultiMesh] = []
var _nodes: Array[MultiMeshInstance3D] = []
var _mats: Array[ShaderMaterial] = []
var _caps: Array[int] = []
var _dimg: Image
var _himg: Image
var _center: Vector2i = Vector2i(99999, 99999)

# ---- P9 缓存结构 ----
# cell -> [PackedFloat32Array x TIER_COUNT]（世界坐标点集，按 LOD 前缀子集）
var _cache: Dictionary = {}
# cell -> {tier: PackedFloat32Array}（已打包实例，16 floats/株）
var _cell_pack: Dictionary = {}
# cell -> {"tier": int, "slots": PackedInt32Array}（MultiMesh 稳定槽位）
var _cell_slots: Dictionary = {}
# 每 tier 的可复用槽位栈
var _free_slots: Array[PackedInt32Array] = []
# 每档一块「行主序」缓冲，布局与 MultiMesh.buffer 完全一致（16 floats/株）：
#   [x.x, y.x, z.x, o.x | x.y, y.y, z.y, o.y | x.z, y.z, z.z, o.z | c0, c1, c2, c3]
# 写入就是原地 memcpy，提交是每档每帧一次 `_mm.buffer = _tier_buf`（一次整块上传）。
# 旧实现是「脏槽位入队 + 每帧 set_instance_transform」：一株约 5µs，3.5ms 预算
# 一帧只够搬一千多株，而一轮重建要重传六万到十万株 → 积压单调涨到 20 万以上，
# 越跑越卡。整块提交是这个数的百分之一，而且没有队列，也就没有积压。
var _tier_buf: Array[PackedFloat32Array] = []
## 已分配容量（按需几何增长，上限 _caps[t]）：容量就是 MultiMesh 的 instance_count，
## 因此不再一上来就分配 142 万个槽位（旧实现光这几块缓冲就 91MB）。
var _tier_cap: Array[int] = [0, 0, 0, 0]
var _tier_dirty: Array[bool] = [false, false, false, false]
var _flush_us: int = 0
var _tier_write: Array[int] = [0, 0, 0, 0]
var _cache_sig: String = ""
var _quota_perms: Array = []
var _cache_order: Array[Vector2i] = []
var _cache_hits: int = 0
var _cache_misses: int = 0
var _slot_reuse: int = 0
var _skipped_rebuilds: int = 0
## S0/第 3 步：本轮释放的 cell/槽位数，以及上传积压量（dirty 队列长度）。
var _freed_cells: int = 0
var _freed_slots: int = 0
## 释放原因拆分：tier 变了 / 整体离开视野（视锥或半径）。
var _freed_tier: int = 0
var _freed_out: int = 0

# 近景急件状态
var _near_center: Vector2i = Vector2i(99999, 99999)
var _near_cells: Dictionary = {}          # 当前托管给近景层的 cell 集合
## cell -> PackedFloat32Array（该格自己的行主序实例块，已按 MultiMesh buffer 布局排好）。
## 主线程不做逐株搬运：打包线程直接产出这个布局，这里只存/删引用；
## 提交时按 C 速度 append_array 拼成整块，一次 `buffer =` 推给显卡。
var _near_slots: Dictionary = {}
var _near_mm: MultiMesh = null
var _near_node: MultiMeshInstance3D = null
var _near_write: int = 0                  # 上一次提交的实例数
var _near_cap: int = 0                    # 已分配的实例容量（只增不减）
var _near_mat: ShaderMaterial = null
## 近景层待提交状态：整块 buffer 一次提交，所以只需要「有没有改过」。
var _near_job: Array = []                  # 待打包 [cell, ...]
var _near_task_job: Array = []
var _near_task_out: Array = []
var _near_task_id: int = -1
var _near_waiting: Dictionary = {}
var _near_t_ctx: Dictionary = {}            # 网格快照，跟 _near_t_in 一起在锁内交接
var _near_dir: Vector2 = Vector2.ZERO      # 平滑后的行进方向（格坐标），用于预取
var _near_dirty: bool = false
var _near_flush_us: int = 0
var _near_task_ms: float = 0.0
var _near_task_us: int = 0
# 专用线程：WorkerThreadPool 会被整轮的 4 个 worker 占满，急件任务排在队尾要等
# 200~360ms（实测），所以近景打包自己起一条线程，不和整轮抢池子。
var _near_thread: Thread = null
var _near_mutex: Mutex = null
var _near_sem: Semaphore = null
var _near_quit: bool = false
var _near_t_in: Array = []
var _near_t_out: Array = []
var _near_built: int = 0                  # 本次跨格新建/升档的 cell 数
var _near_ms: float = 0.0                 # 急件本帧墙钟
var _near_fail: int = 0                   # 生成失败/容量不足次数
var _near_nocache: int = 0                # 连点集都没有、只能等整轮的次数
var _near_applied: int = 0                # 真正建成（含 worker 回填）的格数

# ---- P10：tier0 显卡常驻环带 ----------------------------------------------
var _gpu_on: bool = false
var _node_active: bool = true
var _gpu_node: MultiMeshInstance3D = null
var _gpu_mm: MultiMesh = null
var _gpu_mat: ShaderMaterial = null
var _gpu_ready: bool = false
var _gpu_grid_tex: ImageTexture = null
var _gpu_ring_tex: ImageTexture = null
var _gpu_perm_tex: ImageTexture = null
## 高度/法线/生长纹理的原始浮点（65×65×4）由网格线程填、主线程取回后上传。
var _gpu_grid_payload: PackedFloat32Array = PackedFloat32Array()
var _gpu_grid_payload_n: int = 0
var _gpu_grid_payload_rect: Rect2 = Rect2()
var _gpu_grid_rect: Rect2 = Rect2()
var _gpu_grid_tex_n: int = 0
## 密度缓存：Vector2i cell -> n0（由专用线程按相机格邻域预计算，1.6ms/格）。
var _gpu_dense_cells: Dictionary = {}
var _gpu_dense_mutex: Mutex = null
var _gpu_dense_sem: Semaphore = null
var _gpu_dense_thread: Thread = null
var _gpu_dense_target: Vector2i = Vector2i(99999, 99999)
var _gpu_dense_seed: int = 0
var _gpu_dense_quit: bool = false
var _gpu_dense_version: int = 0
var _gpu_cam_cell: Vector2i = Vector2i(99999, 99999)
var _gpu_ring_origin: Vector2i = Vector2i(99999, 99999)
var _gpu_ring_missing: int = GPU_RING_CELLS
var _gpu_ring_version: int = -1
var _gpu_ring_instances: int = 0

# 高度/密度/生长格
var _hg_n: int = 97
var _hg_cur_n: int = 97
var _hg_data: PackedFloat32Array = PackedFloat32Array()
var _rd_n: int = 65
var _rd_data: PackedFloat32Array = PackedFloat32Array()   # 密度
var _rg_data: PackedFloat32Array = PackedFloat32Array()   # P9 生长因子

# 并行 / 状态机
var _build_cells: Array[Vector2i] = []
var _desired: Dictionary = {}
var _work_items: Array[Vector2i] = []
var _worker_out: Array = []
var _worker_cache: Array = []
var _worker_point_ms: Array[int] = []
var _worker_pack_ms: Array[int] = []
var _group_id: int = -1
var _grid_id: int = -1
var _phase: int = 0   # 0 idle / 1 网格+归还 / 2 worker group / 3 合并（逐帧落位）
var _gen: int = 0
var _total: int = 0
var _busy: bool = false
var _last_ms: int = 0
var _build_start_ms: int = 0
var _grid_ms: int = 0
# S0 归因：grid 的墙钟拆成 主线程准备(pre) + 线程池排队(queue) + 真正计算(cpu) + 检测延迟。
# 只有 cpu 是算法成本；queue 说明被别的任务占住了池子。
var _grid_pre_ms: int = 0
## gridpre 的主线程分段（rep/span/free/cflt/work/evict，单位 ms）
var _grid_pre_split: String = ""
var _grid_queue_ms: int = 0
var _grid_cpu_ms: int = 0
var _grid_submit_us: int = 0
# S0：height / density 两个格各自的 cpu 与「新算点数 / 复用点数」。
# 复用点数是 B2 边条复用的实际命中量；新算点数才是真正的成本来源。
var _hg_cpu_ms: int = 0
var _dg_cpu_ms: int = 0
var _hg_new_pts: int = 0
var _hg_reuse_pts: int = 0
var _dg_new_pts: int = 0
var _dg_reuse_pts: int = 0
var _hg_fallback: int = 0
## S0：本轮的环覆盖摘要（主线程写，worker 只读）。
var _grid_rings: String = ""
var _grid_world_ctr: Vector2 = Vector2.ZERO
var _worker_ms: int = 0
var _merge_ms: int = 0
# 合并拆帧（phase 3）：队列、游标、累计值。完成一次才整体对外生效（_total/可见数）。
var _merge_queue: Array[Vector2i] = []
var _merge_i: int = 0
var _merge_total: int = 0
var _merge_frames: int = 0
var _merge_us: int = 0
var _merge_one_max_us: int = 0
var _merge_prune_us: int = 0
var _prune_max_us: int = 0
var _prune_keys: Array = []
var _prune_i: int = 0
# 归还槽位也拆帧（phase 1 里藏在等网格线程的空档）
var _release_cells: Array[Vector2i] = []
var _release_i: int = 0
var _release_us: int = 0
## gridpre 的分段（ms）：主线程哪一段在吃时间
var _pre_rep_ms: int = 0
var _pre_span_ms: int = 0
var _pre_rlist_ms: int = 0
var _pre_cflt_ms: int = 0
var _pre_evict_ms: int = 0
var _pre_work_ms: int = 0
var _build_focus: Vector3 = Vector3.ZERO
var _cull_fwd: Vector3 = Vector3.FORWARD
var _last_cull_fwd: Vector3 = Vector3.FORWARD
var _cull_enabled: bool = false
var _frustum_culled: int = 0
var _cull_planes: Array[Vector4] = []


## P7：由桥接层注入 world，切到运行时动态生成模式（无离线 chunk 依赖）。
func setup_runtime(w: Object, radius_m: float) -> void:
	world = w
	runtime_mode = true
	radius = radius_m
	if is_inside_tree():
		_reprepare_runtime()


func _reprepare_runtime() -> void:
	if not runtime_mode:
		return
	# P9：格矩形按 8×8 cell 量化；玩家在同一量化块内移动不重建高度/密度格。
	var q: Vector2i = Vector2i(
		floori(float(_center.x) / float(grid_quant_cells)) * grid_quant_cells,
		floori(float(_center.y) / float(grid_quant_cells)) * grid_quant_cells)
	if q == _rt_quant:
		return
	_rt_quant = q
	# B2：量化块 64m = 12 个格间距。pad 也取整到格步长，
	# 于是新旧矩形在重叠区的格点世界坐标完全一致，可以逐点复用。
	# 格数保持 65×65（与原密度格一致），避免细化采样意外改变草密度。
	var step: float = tile_size * float(grid_quant_cells) / float(GRID_LATTICE_PER_QUANT)
	var pad_raw: float = radius + float(grid_quant_cells) * tile_size
	var pad: float = ceili(pad_raw / step) * step
	var origin := Vector2(
		floorf((float(q.x) * tile_size - pad) / step) * step,
		floorf((float(q.y) * tile_size - pad) / step) * step)
	# 保存旧格用于边条增量重建。_build_height_grid/_build_density_grid 跑在 worker 里，
	# 这里复制一次，主线程随后不会再写这些数组。
	_grid_prev_rect = terrain_rect if not _hg_data.is_empty() else Rect2()
	_grid_prev_n = _hg_cur_n if not _hg_data.is_empty() else 0
	_hg_prev = _hg_data.duplicate()
	_rd_prev = _rd_data.duplicate()
	_rg_prev = _rg_data.duplicate()
	_grid_step_m = step
	_grid_n = int(round(pad * 2.0 / step)) + 1
	_hg_cur_n = _grid_n
	_rd_n = _grid_n
	_rt_rect = Rect2(origin, Vector2(pad * 2.0, pad * 2.0))
	terrain_rect = _rt_rect
	_grid_dirty = true
	# S0：在主线程记录环覆盖摘要（worker 里读 Dictionary 会与主线程写冲突）。
	_grid_rings = ""
	_grid_world_ctr = Vector2.ZERO
	if world != null and is_instance_valid(world):
		_grid_world_ctr = Vector2(world.get("_center_committed"))
		var dr: Dictionary = world.get("_depth_rings") if world.get("_depth_rings") != null else {}
		for idx: int in dr.keys():
			var src: Dictionary = dr[idx]
			_grid_rings += "%d:%.0f@%.0f,%.0f " % [
					idx, float(src.get("half", 0.0)),
					float(src.get("cx", 0.0)), float(src.get("cz", 0.0))]
	# 安全复用区：离新旧矩形边界至少一格 + 半 cell。区域内的 cell 双线性插值
	# 用到的四个格点在新旧格里是同一世界点，打包结果可原样沿用。
	_grid_safe_rect = Rect2()
	if _grid_prev_rect.size.x > 0.0 and _rt_rect.size.x > 0.0:
		var inter: Rect2 = _grid_prev_rect.intersection(_rt_rect)
		var margin: float = step + tile_size * 0.5
		if inter.size.x > margin * 2.0 and inter.size.y > margin * 2.0:
			_grid_safe_rect = Rect2(inter.position + Vector2(margin, margin),
					inter.size - Vector2(margin * 2.0, margin * 2.0))
	# B1：风相位坐标改为绝对世界坐标，field_origin 固定为原点。
	# 这样滑格后复用旧 pack 时 v_world 不会跟着 origin 漂移。
	for mat: ShaderMaterial in _mats:
		mat.set_shader_parameter("field_origin", Vector2.ZERO)


func _ready() -> void:
	_ensure_quota_perms()
	# P10：解析开关 + 参数边界（只支持默认几何：8m 格 / 15m 清晰档 / 全量密度 / quota）。
	_gpu_on = gpu_tier0
	for a: String in OS.get_cmdline_user_args():
		if a == "--gpu-tier0=0":
			_gpu_on = false
		elif a == "--gpu-tier0=1":
			_gpu_on = true
	if _gpu_on and (not is_equal_approx(tile_size, 8.0) or not is_equal_approx(lod_near, 15.0)
			or not quota_mode or preview_density < 0.999 or decimation_mode != 0):
		push_warning("GrassScatter: gpu_tier0 需要 tile_size=8 / lod_near=15 / quota_mode / 全密度，已回退旧路径")
		_gpu_on = false
	if runtime_mode:
		_reprepare_runtime()
	else:
		_load_chunk_index()
		if density_map != null:
			_dimg = density_map.get_image()
		if height_map != null:
			_himg = height_map.get_image()
	var shader: Shader = load(SHADER_PATH) as Shader
	_caps = [max_tier0, max_tier1, max_tier2, max_tier3]
	var normal_tex: ImageTexture = _make_normal_map()
	for t in range(TIER_COUNT):
		var mat := ShaderMaterial.new()
		mat.shader = shader
		mat.set_shader_parameter("lod_tier", t)
		mat.set_shader_parameter("near_dist", lod_near)
		mat.set_shader_parameter("mid_dist", lod_mid)
		# P0-2：tier3 dither 渐隐起点/外缘（setup_runtime 已把 radius 设为草海半径）
		mat.set_shader_parameter("far_dist", lod_far)
		mat.set_shader_parameter("field_radius", radius)
		mat.set_shader_parameter("field_origin", terrain_rect.position)
		mat.set_shader_parameter("wind_direction", wind_direction)
		mat.set_shader_parameter("wind_strength", wind_strength)
		mat.set_shader_parameter("gust_wavelength", gust_wavelength)
		mat.set_shader_parameter("gust_speed", gust_speed)
		mat.set_shader_parameter("jitter_speed", jitter_speed)
		mat.set_shader_parameter("wind_enabled", 1.0 if wind_enabled else 0.0)
		mat.set_shader_parameter("sun_dir", sun_dir.normalized())
		mat.set_shader_parameter("patch_normal_tex", normal_tex)
		_mats.append(mat)
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_custom_data = true
		mm.mesh = _tier_mesh(t)
		mm.instance_count = 0
		mm.visible_instance_count = 0
		_mm.append(mm)
		var mi := MultiMeshInstance3D.new()
		mi.name = ["Tier0_Full", "Tier1_Cross3", "Tier2_Card", "Tier3_FarNormalPatch"][t]
		mi.multimesh = mm
		mi.material_override = mat
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)
		_nodes.append(mi)
	# 缓冲按需增长：初始 0，第一轮重建边分配边长，长到实际用量就停。
	# 这样「提交一块」是一个几 MB 的 memcpy，而不是按最坏容量 142 万槽位来搬。
	for t in range(TIER_COUNT):
		_tier_buf.append(PackedFloat32Array())
		_tier_cap[t] = 0
		_tier_dirty[t] = false
		_free_slots.append(PackedInt32Array())
	# 近景独立一层：外观复用 tier0 的网格与材质，但槽位自己一套，
	# 整轮重建（含它那份落后的中心）永远碰不到，脚下就不会被拆掉。
	_near_mat = (_mats[0] as ShaderMaterial).duplicate()
	_near_mat.set_shader_parameter("lod_tier", 0)
	_mats.append(_near_mat)
	# 近景缓冲自己按需长（只增不减）；每格自己的行主序块在 flush 时拼成整块提交。
	_near_cap = 0
	_near_mm = MultiMesh.new()
	_near_mm.transform_format = MultiMesh.TRANSFORM_3D
	_near_mm.use_custom_data = true
	_near_mm.mesh = _tier_mesh(0)
	_near_mm.instance_count = 0
	_near_mm.visible_instance_count = 0
	_near_node = MultiMeshInstance3D.new()
	_near_node.name = "Near_Feet"
	_near_node.multimesh = _near_mm
	_near_node.material_override = _near_mat
	_near_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(_near_node)
	if near_fastlane and not _gpu_on:
		_near_mutex = Mutex.new()
		_near_sem = Semaphore.new()
		_near_thread = Thread.new()
		_near_thread.start(Callable(self, "_near_thread_loop"))
	if _gpu_on:
		_gpu_init()
	print("GRASS scatter ready chunks=", _chunk_offsets.size(), " tiers=", TIER_COUNT,
			" gpu_tier0=", _gpu_on)


## P9：程序化 64×64 切线空间法线贴图（供 tier3 大贴片使用，无外部资产依赖）。
func _make_normal_map() -> ImageTexture:
	var n: int = 64
	var img: Image = Image.create(n, n, false, Image.FORMAT_RGB8)
	var h := func(x: int, y: int) -> float:
		var xx: float = float((x + n) % n) / 8.0
		var yy: float = float((y + n) % n) / 8.0
		return TerrainKernel.value_noise(xx, yy, 1907)
	for y in range(n):
		for x in range(n):
			var dx: float = h.call(x + 1, y) - h.call(x - 1, y)
			var dy: float = h.call(x, y + 1) - h.call(x, y - 1)
			var v: Vector3 = Vector3(-dx * 2.2, -dy * 2.2, 1.0).normalized()
			img.set_pixel(x, y, Color(v.x * 0.5 + 0.5, v.y * 0.5 + 0.5, v.z * 0.5 + 0.5, 1.0))
	return ImageTexture.create_from_image(img)


func _load_chunk_index() -> void:
	var f: FileAccess = FileAccess.open(CHUNK_PATH, FileAccess.READ)
	if f == null:
		push_error("GrassScatter: 缺少 " + CHUNK_PATH + "，请先运行 tools/gen_grass_chunks.py")
		return
	var magic: int = f.get_32()
	_chunk_nx = f.get_32()
	_chunk_ny = f.get_32()
	_chunk_xmin = f.get_32()
	_chunk_ymin = f.get_32()
	if _chunk_xmin >= 2147483648:
		_chunk_xmin -= 4294967296
	if _chunk_ymin >= 2147483648:
		_chunk_ymin -= 4294967296
	f.get_float()
	if magic != 1195463507:
		push_error("GrassScatter: chunk 文件格式错误")
		f.close()
		return
	for i in range(_chunk_nx * _chunk_ny):
		_chunk_offsets.append(f.get_32())
	f.close()


## P9：tier3 大贴片带 NORMAL；tier0 用真草叶；tier1/2 保持旧几何。
func _tier_mesh(t: int) -> ArrayMesh:
	if use_l1_blade and t == 0:
		return GrassBladeMesh.build()
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var cols := PackedColorArray()
	var idx := PackedInt32Array()
	# P9：tier3 = 3 片交叉大贴片（2.6m 宽 × 1.1m 高），带逐片法线。
	var planes: int = [2, 3, 1, 3][t]
	var rings: int = [4, 1, 1, 2][t]
	var half_width: float = 0.04 if use_l1_blade else 0.5
	var blade_height: float = 1.2 if use_l1_blade else 1.0
	if t == 3:
		half_width = 1.3
		blade_height = 1.1
	for b in range(planes):
		var a: float = float(b) * TAU / float(planes)
		var nx: float = cos(a)
		var nz: float = sin(a)
		var right: Vector3 = Vector3(nx, 0.0, nz) * half_width
		var base: int = verts.size()
		for i in range(rings):
			var v: float = float(i) / float(rings)
			verts.append(-right + Vector3.UP * v * blade_height)
			verts.append(right + Vector3.UP * v * blade_height)
			uvs.append(Vector2(0.0, v))
			uvs.append(Vector2(1.0, v))
			cols.append(Color(v, 0.0, 0.0, 1.0))
			cols.append(Color(v, 1.0, 0.0, 1.0))
			var nn: Vector3 = Vector3(nx * 0.35, 1.0, nz * 0.35).normalized()
			norms.append(nn)
			norms.append(nn)
		verts.append(Vector3.UP * blade_height)
		uvs.append(Vector2(0.5, 1.0))
		cols.append(Color(1.0, 0.5, 0.0, 1.0))
		norms.append(Vector3.UP)
		var tip: int = verts.size() - 1
		for i in range(rings - 1):
			var q: int = base + i * 2
			idx.append_array([q, q + 1, q + 2, q + 1, q + 3, q + 2])
		var last: int = base + (rings - 1) * 2
		idx.append_array([last, last + 1, tip])
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_COLOR] = cols
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _sample_h(wx: float, wz: float) -> float:
	if runtime_mode and world != null and is_instance_valid(world):
		var h: float = world.ring_height_at(wx, wz)
		if not is_nan(h) and not is_inf(h):
			return h
		# 环还没加载到这里：回退到解析地形高度（贵）。S0 里要统计它。
		_hg_fallback += 1
		return world.ground_height(wx, wz)
	if _himg == null:
		return 0.5
	var uv: Vector2 = (Vector2(wx, wz) - terrain_rect.position) / terrain_rect.size
	if uv.x < 0.0 or uv.x > 1.0 or uv.y < 0.0 or uv.y > 1.0:
		return 0.0
	var px: float = uv.x * float(_himg.get_width() - 1)
	var py: float = uv.y * float(_himg.get_height() - 1)
	var x0: int = int(px)
	var y0: int = int(py)
	var x1: int = mini(x0 + 1, _himg.get_width() - 1)
	var y1: int = mini(y0 + 1, _himg.get_height() - 1)
	var fx: float = px - float(x0)
	var fy: float = py - float(y0)
	var top: float = lerpf(_himg.get_pixel(x0, y0).r, _himg.get_pixel(x1, y0).r, fx)
	var bot: float = lerpf(_himg.get_pixel(x0, y1).r, _himg.get_pixel(x1, y1).r, fx)
	return lerpf(top, bot, fy)


## 旧格索引：只有格点世界坐标完全对齐才返回有效索引。
## 这是 B2 边条复用的前提——错一格就不能复用，否则同一世界点会取到不同近似值。
func _prev_grid_ij(wx: float, wz: float) -> Vector2i:
	if _hg_prev.is_empty() or _grid_prev_n <= 1 or _grid_prev_rect.size.x <= 0.0:
		return Vector2i(-1, -1)
	var sx: float = _grid_prev_rect.size.x / float(_grid_prev_n - 1)
	var sz: float = _grid_prev_rect.size.y / float(_grid_prev_n - 1)
	var fx: float = (wx - _grid_prev_rect.position.x) / sx
	var fz: float = (wz - _grid_prev_rect.position.y) / sz
	var i: int = roundi(fx)
	var j: int = roundi(fz)
	if i < 0 or j < 0 or i >= _grid_prev_n or j >= _grid_prev_n:
		return Vector2i(-1, -1)
	if absf(fx - float(i)) > 0.01 or absf(fz - float(j)) > 0.01:
		return Vector2i(-1, -1)
	return Vector2i(i, j)


func _build_height_grid() -> void:
	_hg_new_pts = 0
	_hg_reuse_pts = 0
	_hg_fallback = 0
	var n: int = _hg_n if not runtime_mode else maxi(_grid_n, 2)
	_hg_cur_n = n
	var step_x: float = terrain_rect.size.x / float(n - 1)
	var step_z: float = terrain_rect.size.y / float(n - 1)
	_hg_data.resize(n * n * 3)
	var use_prev: bool = runtime_mode and not _hg_prev.is_empty() and _grid_prev_n == n
	for j in range(n):
		for i in range(n):
			var wx: float = terrain_rect.position.x + float(i) * step_x
			var wz: float = terrain_rect.position.y + float(j) * step_z
			var ij: Vector2i = _prev_grid_ij(wx, wz) if use_prev else Vector2i(-1, -1)
			if ij.x >= 0:
				# 重叠区格点完全对齐：高度是纯函数，直接复用旧格。
				_hg_data[(i + j * n) * 3] = _hg_prev[(ij.x + ij.y * _grid_prev_n) * 3]
				_hg_reuse_pts += 1
			else:
				_hg_data[(i + j * n) * 3] = _sample_h(wx, wz)
				_hg_new_pts += 1
	var inv_dx: float = 1.0 / (2.0 * step_x)
	var inv_dz: float = 1.0 / (2.0 * step_z)
	var hgrad: float = 1.0 if runtime_mode else height_scale
	# 法线依赖周围格，边界带必须重算；n=85 时全量刷一次也只有 7k 点，代价可忽略。
	for j in range(n):
		var j0: int = maxi(j - 1, 0)
		var j1: int = mini(j + 1, n - 1)
		for i in range(n):
			var i0: int = maxi(i - 1, 0)
			var i1: int = mini(i + 1, n - 1)
			var o: int = (i + j * n) * 3
			var dhx: float = (_hg_data[(i1 + j * n) * 3] - _hg_data[(i0 + j * n) * 3]) * inv_dx * hgrad
			var dhz: float = (_hg_data[(i + j1 * n) * 3] - _hg_data[(i + j0 * n) * 3]) * inv_dz * hgrad
			var nrm: Vector3 = Vector3(-dhx, 1.0, -dhz).normalized()
			_hg_data[o + 1] = nrm.x
			_hg_data[o + 2] = nrm.z


func _grid_world_y(h01_or_y: float) -> float:
	if runtime_mode:
		return h01_or_y
	return base_height + h01_or_y * height_scale


func _grid_query(wx: float, wz: float) -> Vector3:
	return _grid_query_hg(wx, wz, _hg_data, _hg_cur_n, terrain_rect)


## 同一套插值，但网格/矩形由调用方给（急件通道用快照，避免和格重建抢同一块内存）。
func _grid_query_hg(wx: float, wz: float, data: PackedFloat32Array, n: int,
		rect: Rect2) -> Vector3:
	var fx: float = (wx - rect.position.x) / rect.size.x * float(n - 1)
	var fz: float = (wz - rect.position.y) / rect.size.y * float(n - 1)
	var x0: int = clampi(int(floor(fx)), 0, n - 1)
	var z0: int = clampi(int(floor(fz)), 0, n - 1)
	var x1: int = mini(x0 + 1, n - 1)
	var z1: int = mini(z0 + 1, n - 1)
	var tx: float = clampf(fx - float(x0), 0.0, 1.0)
	var tz: float = clampf(fz - float(z0), 0.0, 1.0)
	var out := Vector3.ZERO
	for k in range(3):
		var a: float = data[(x0 + z0 * n) * 3 + k]
		var b: float = data[(x1 + z0 * n) * 3 + k]
		var c: float = data[(x0 + z1 * n) * 3 + k]
		var d: float = data[(x1 + z1 * n) * 3 + k]
		out[k] = lerpf(lerpf(a, b, tx), lerpf(c, d, tx), tz)
	return out


func _sample_d(wx: float, wz: float) -> float:
	if _dimg == null:
		return 1.0
	var uv: Vector2 = (Vector2(wx, wz) - terrain_rect.position) / terrain_rect.size
	if uv.x < 0.0 or uv.x > 1.0 or uv.y < 0.0 or uv.y > 1.0:
		return 0.0
	var px: float = uv.x * float(_dimg.get_width() - 1)
	var py: float = uv.y * float(_dimg.get_height() - 1)
	var x0: int = int(px)
	var y0: int = int(py)
	var x1: int = mini(x0 + 1, _dimg.get_width() - 1)
	var y1: int = mini(y0 + 1, _dimg.get_height() - 1)
	var fx: float = px - float(x0)
	var fy: float = py - float(y0)
	var top: float = lerpf(_dimg.get_pixel(x0, y0).r, _dimg.get_pixel(x1, y0).r, fx)
	var bot: float = lerpf(_dimg.get_pixel(x0, y1).r, _dimg.get_pixel(x1, y1).r, fx)
	return lerpf(top, bot, fy)


## P9：运行时高度/密度/生长格。密度叠乘 TerrainWorld.grass_traits_at()（坡度/湿度/海拔），
## 草高由生长因子调制 —— 换 seed / preset / vertical_exaggeration 会得到不同草海。
func _build_density_grid() -> void:
	if not runtime_mode or world == null or not is_instance_valid(world):
		return
	_dg_new_pts = 0
	_dg_reuse_pts = 0
	var n: int = maxi(_grid_n, 2)
	_rd_n = n
	# 第 2 步：quota 模式下覆盖场通道已无消费者（位置数量改由 CoverageField 解析配额），
	# 停建它可省掉每点一次 grass_cover_at（两次 value_noise）。
	# 生长因子 _rg_data 仍要保留：_pack_points 用它算草高（P9 高度耦合）。
	var want_cover: bool = not quota_mode
	if want_cover:
		_rd_data.resize(n * n)
	else:
		_rd_data = PackedFloat32Array()
	_rg_data.resize(n * n)
	var step_x: float = terrain_rect.size.x / float(n - 1)
	var step_z: float = terrain_rect.size.y / float(n - 1)
	# 复用判据必须挂在 _rg_prev 上：quota 模式下 _rd_data 为空，
	# 若仍以 _rd_prev 判空会让边条复用永远失效（4255 点全量重算）。
	var use_prev: bool = not _rg_prev.is_empty() and _grid_prev_n == n
	for j in range(n):
		var wz: float = terrain_rect.position.y + float(j) * step_z
		for i in range(n):
			var wx: float = terrain_rect.position.x + float(i) * step_x
			var ij: Vector2i = _prev_grid_ij(wx, wz) if use_prev else Vector2i(-1, -1)
			var copy_ok: bool = ij.x >= 0
			if copy_ok:
				# 新旧格边界附近的坡度/草高会受新进入的边条影响，必须重算两圈。
				var near_old: bool = (ij.x <= 2 or ij.y <= 2
						or ij.x >= _grid_prev_n - 3 or ij.y >= _grid_prev_n - 3)
				var near_new: bool = (i <= 2 or j <= 2 or i >= n - 3 or j >= n - 3)
				copy_ok = not near_old and not near_new
			if copy_ok:
				var pi: int = ij.x + ij.y * _grid_prev_n
				if want_cover:
					_rd_data[j * n + i] = _rd_prev[pi]
				_rg_data[j * n + i] = _rg_prev[pi]
				_dg_reuse_pts += 1
				continue
			if height_coupling:
				var q: Vector3 = _grid_query(wx, wz)
				var slope01: float = clampf(Vector2(q.y, q.z).length(), 0.0, 1.0)
				var traits: Vector2 = world.grass_traits_at(wx, wz, _grid_world_y(q.x), slope01)
				if want_cover:
					_rd_data[j * n + i] = clampf(world.grass_cover_at(wx, wz) * traits.x, 0.0, 1.0)
				_rg_data[j * n + i] = traits.y
			else:
				if want_cover:
					_rd_data[j * n + i] = world.grass_cover_at(wx, wz)
				_rg_data[j * n + i] = 1.0
			_dg_new_pts += 1


func _rt_sample(data: PackedFloat32Array, wx: float, wz: float) -> float:
	return _rt_sample_hg(data, wx, wz, _rd_n, terrain_rect)


func _rt_sample_hg(data: PackedFloat32Array, wx: float, wz: float, n: int,
		rect: Rect2) -> float:
	if data.is_empty():
		return 0.7 if data == _rd_data else 1.0
	var fx: float = (wx - rect.position.x) / rect.size.x * float(n - 1)
	var fz: float = (wz - rect.position.y) / rect.size.y * float(n - 1)
	# P2-2：fx/fz 可能为负（terrain_rect 在世界原点附近时），int() 向零截断
	# 会把 -0.7 变成 0，导致同一世界点在不同 rect 下取到不同格。必须 floor。
	var x0: int = clampi(floori(fx), 0, n - 1)
	var z0: int = clampi(floori(fz), 0, n - 1)
	var x1: int = mini(x0 + 1, n - 1)
	var z1: int = mini(z0 + 1, n - 1)
	var tx: float = clampf(fx - float(x0), 0.0, 1.0)
	var tz: float = clampf(fz - float(z0), 0.0, 1.0)
	return lerpf(lerpf(data[z0 * n + x0], data[z0 * n + x1], tx),
			lerpf(data[z1 * n + x0], data[z1 * n + x1], tx), tz)


func _rt_density(wx: float, wz: float) -> float:
	# 第 2 步：quota 模式不再烘焙覆盖场格（无消费者）。此时按需解析求值，
	# 公式必须与格里的完全一致（cover × 生长耦合 traits.x），否则拿它做基线的
	# 验收工具会误判密度变化。慢，但不进主路径。
	if _rd_data.is_empty() and runtime_mode and world != null and is_instance_valid(world):
		var cover: float = world.grass_cover_at(wx, wz)
		if not height_coupling:
			return cover
		var q: Vector3 = _grid_query(wx, wz) if not _hg_data.is_empty() else Vector3.ZERO
		var slope01: float = clampf(Vector2(q.y, q.z).length(), 0.0, 1.0)
		var traits: Vector2 = world.grass_traits_at(wx, wz, _grid_world_y(q.x), slope01)
		return clampf(cover * traits.x, 0.0, 1.0)
	return _rt_sample(_rd_data, wx, wz)


func _rt_growth(wx: float, wz: float) -> float:
	return _rt_sample(_rg_data, wx, wz)


## 每 cell 点集：先查传入的局部缓存（worker 各持一份，避免跨线程写共享 Dictionary）。
func _chunk_points(c: Vector2i, tier: int, pc: Dictionary) -> PackedFloat32Array:
	if pc.has(c):
		return (pc[c] as Array)[tier]
	# P9-bugfix：worker 局部缓存每轮都是空字典，而全局 _cache 之前只写不读，
	# 导致每次重建都重跑 40×40 候选 + 密度采样。点集只依赖世界坐标/seed，
	# 与玩家中心无关，命中即可安全复用（同时让草点跨 recentre 严格稳定）。
	var cached: Variant = _cache.get(c)
	if cached != null:
		pc[c] = cached
		return (cached as Array)[tier]
	if runtime_mode:
		return _runtime_chunk_points(c, tier, pc)
	var empty := PackedFloat32Array()
	var ix: int = c.x - _chunk_xmin
	var iy: int = c.y - _chunk_ymin
	if ix < 0 or iy < 0 or ix >= _chunk_nx or iy >= _chunk_ny:
		pc[c] = [empty, empty, empty, empty]
		return empty
	var idx: int = ix + iy * _chunk_nx
	var f: FileAccess = FileAccess.open(CHUNK_PATH, FileAccess.READ)
	if f == null:
		return empty
	f.seek(_chunk_offsets[idx])
	var count: int = f.get_32()
	var buf: PackedByteArray = f.get_buffer(count * 8)
	f.close()
	var raw: PackedFloat32Array = buf.to_float32_array()
	var steps: Array[int] = [1, 2, 10, 30]
	var ox: float = float(c.x) * tile_size
	var oz: float = float(c.y) * tile_size
	var sets: Array = []
	for t in range(TIER_COUNT):
		sets.append(PackedFloat32Array())
	var writes: Array[int] = [0, 0, 0, 0]
	var bn: bool = decimation_mode == 1
	var scramble: float = TerrainKernel.hash2(float(c.x), float(c.y), seed + 77)
	var thresholds: Array[float] = [1.0, 0.5, 0.1, 0.034]
	var caps_ratio: Array[float] = [1.05, 0.62, 0.18, 0.06]
	for t in range(TIER_COUNT):
		var npoints: int = ceili(float(count) * (caps_ratio[t] if bn else 1.0 / float(steps[t])))
		(sets[t] as PackedFloat32Array).resize(npoints * 2)
	for i in range(count):
		var wx: float = ox + raw[i * 2]
		var wz: float = oz + raw[i * 2 + 1]
		var rank: float = 0.0
		if bn:
			var x: float = float(i) * 0.6180339887 + scramble
			rank = x - floorf(x)
		for t in range(TIER_COUNT):
			var keep: bool = (i % steps[t] == 0) if not bn else (rank < thresholds[t])
			if keep:
				var w: int = writes[t]
				var st: PackedFloat32Array = sets[t]
				if w + 1 < st.size():
					st[w] = wx
					st[w + 1] = wz
					writes[t] = w + 2
	for t in range(TIER_COUNT):
		(sets[t] as PackedFloat32Array).resize(writes[t])
	pc[c] = sets
	return sets[tier]


func _runtime_chunk_points(c: Vector2i, tier: int, pc: Dictionary) -> PackedFloat32Array:
	if pc.has(c):
		return (pc[c] as Array)[tier]
	if quota_mode:
		return _runtime_chunk_points_quota(c, tier, pc)
	var steps: Array[int] = [1, 2, 10, 30]
	var ox: float = float(c.x) * tile_size
	var oz: float = float(c.y) * tile_size
	var grid: int = 40
	var cell_m: float = tile_size / float(grid)
	var candidates: Array[Vector2] = []
	for j in range(grid):
		for i in range(grid):
			var h1: float = TerrainKernel.hash2(c.x * grid + i, c.y * grid + j, seed + 501)
			var h2: float = TerrainKernel.hash2(c.x * grid + i, c.y * grid + j, seed + 502)
			var px: float = ox + (float(i) + 0.15 + h1 * 0.7) * cell_m
			var pz: float = oz + (float(j) + 0.15 + h2 * 0.7) * cell_m
			var cover: float = _rt_density(px, pz)
			var keep: float = TerrainKernel.hash2(int(round(px * 10.0)), int(round(pz * 10.0)), seed + 503)
			if keep > cover:
				continue
			candidates.append(Vector2(px, pz))
	var sets: Array = []
	for t in range(TIER_COUNT):
		var take: int = ceili(float(candidates.size()) / float(steps[t]))
		var buf: PackedFloat32Array = PackedFloat32Array()
		buf.resize(take * 2)
		var w: int = 0
		for i in range(0, candidates.size(), steps[t]):
			if w + 1 >= buf.size():
				break
			buf[w] = candidates[i].x
			buf[w + 1] = candidates[i].y
			w += 2
		buf.resize(w)
		sets.append(buf)
	pc[c] = sets
	return sets[tier]


## 阶段 3：解析配额。只读 CoverageField.grass_density 单通道。
## tier0 基准 n0=round(grass_density*MAX_PER_CELL)；tier1/2/3 是同一序列的
## stride 子集，位置只由 (cell_x, cell_y, k) 决定，tier 不进入 hash。
func _runtime_chunk_points_quota(c: Vector2i, tier: int, pc: Dictionary) -> PackedFloat32Array:
	if pc.has(c):
		return (pc[c] as Array)[tier]
	var ox: float = float(c.x) * tile_size
	var oz: float = float(c.y) * tile_size
	var cell_m: float = tile_size / float(QUOTA_GRID)
	# 密度用世界 seed（与 _build_density_grid / 地形一致）；位置 hash 仍用 scatter seed。
	var world_seed: int = seed
	if world != null and is_instance_valid(world):
		world_seed = int(world.seed)
	var gd: float = float(CoverageField.sample(c.x, c.y, world_seed)["grass_density"])
	var n0: int = clampi(roundi(gd * float(MAX_PER_CELL)), 0, MAX_PER_CELL)
	var perm: PackedInt32Array = _quota_perm_for(c)
	var offset: int = int(TerrainKernel.hash2(c.x, c.y, seed + 602)
			* float(MAX_PER_CELL)) % MAX_PER_CELL
	var sets: Array = []
	# 先算一遍完整的 tier0 序列，其余三档按 stride 直接从它拷贝。
	# 位置只由 (cell,k) 决定，所以 stride 子集与逐个重算完全等价（顺序也一致），
	# 但省掉 1/2+1/10+1/30 ≈ 63% 的位置 hash 与置换查表。
	var base := PackedFloat32Array()
	base.resize(n0 * 2)
	for k in range(n0):
		var slot: int = perm[(k + offset) % MAX_PER_CELL]
		var gx: int = slot % QUOTA_GRID
		var gz: int = slot / QUOTA_GRID
		# 抖动只依赖 (cell,k)：同一株草在四档位置完全相同。
		var h1: float = TerrainKernel.hash2(c.x * MAX_PER_CELL + k,
				c.y * MAX_PER_CELL - k, seed + 501)
		var h2: float = TerrainKernel.hash2(c.x * MAX_PER_CELL + k + 911,
				c.y * MAX_PER_CELL - k - 577, seed + 502)
		base[k * 2] = ox + (float(gx) + 0.15 + h1 * 0.7) * cell_m
		base[k * 2 + 1] = oz + (float(gz) + 0.15 + h2 * 0.7) * cell_m
	for t in range(TIER_COUNT):
		var step: int = QUOTA_STEPS[t]
		if step == 1:
			sets.append(base)
			continue
		var cnt: int = ceili(float(n0) / float(step))
		var buf := PackedFloat32Array()
		buf.resize(cnt * 2)
		var w: int = 0
		for idx in range(cnt):
			var k: int = idx * step
			if k >= n0:
				break
			buf[w] = base[k * 2]
			buf[w + 1] = base[k * 2 + 1]
			w += 2
		buf.resize(w)
		sets.append(buf)
	pc[c] = sets
	return sets[tier]


## cell 级固定置换：4 份预生成 Fisher-Yates，按 cell hash 选一份 + 旋转偏移。
## 任意前缀都是均匀子集，且与 n0/tier 无关；置换本身不依赖 seed。
func _ensure_quota_perms() -> void:
	# 必须在主线程、worker 启动前完成；worker 只读，避免懒加载竞态。
	if _quota_perms.size() == QUOTA_PERM_COUNT:
		return
	_quota_perms.clear()
	for p in range(QUOTA_PERM_COUNT):
		var perm := PackedInt32Array()
		perm.resize(MAX_PER_CELL)
		for i in range(MAX_PER_CELL):
			perm[i] = i
		var state: int = 0x9E3779B9 + p * 0x85EBCA6B
		for i in range(MAX_PER_CELL - 1, 0, -1):
			state = (state * 1664525 + 1013904223) & 0xFFFFFFFF
			var j: int = state % (i + 1)
			var tmp: int = perm[i]
			perm[i] = perm[j]
			perm[j] = tmp
		_quota_perms.append(perm)


func _quota_perm_for(c: Vector2i) -> PackedInt32Array:
	var h: float = TerrainKernel.hash2(c.x, c.y, seed + 601)
	var idx: int = mini(int(h * float(QUOTA_PERM_COUNT)), QUOTA_PERM_COUNT - 1)
	return _quota_perms[idx] as PackedInt32Array


func _compute_cull_planes() -> void:
	_cull_planes.clear()
	var cam: Camera3D = get_viewport().get_camera_3d()
	if cam == null or not frustum_cull:
		_cull_enabled = false
		return
	var b: Basis = cam.global_transform.basis
	var fwd: Vector3 = (-b.z).normalized()
	var rgt: Vector3 = b.x.normalized()
	var pos: Vector3 = cam.global_position
	var vp: Vector2 = get_viewport().size
	var aspect: float = maxf(vp.x, 1.0) / maxf(vp.y, 1.0)
	var ty: float = tan(deg_to_rad(cam.fov * 0.5)) * frustum_padding
	var tx: float = ty * aspect
	var far: float = minf(cam.far, radius + tile_size * 2.0)
	var pairs: Array = [
		[-fwd, fwd.dot(pos) + far],
	]
	if cull_sides:
		pairs.append([rgt + fwd * tx, -(rgt + fwd * tx).dot(pos)])
		pairs.append([-rgt + fwd * tx, -(-rgt + fwd * tx).dot(pos)])
	for pr: Array in pairs:
		var n: Vector3 = pr[0]
		_cull_planes.append(Vector4(n.x, n.y, n.z, float(pr[1])))
	_cull_enabled = true


func _cell_in_frustum(cell: Vector2i) -> bool:
	# 滑格当帧 terrain_rect 已前移但格数据还在 worker 里重建，旧数据配新 rect 会误剔除；
	# 这一轮先保守收全视野，下一轮再用新格精确剔除。
	if not _cull_enabled or _grid_dirty or _hg_data.is_empty():
		return true
	var cx: float = (float(cell.x) + 0.5) * tile_size
	var cz: float = (float(cell.y) + 0.5) * tile_size
	var x0: float = float(cell.x) * tile_size
	var z0: float = float(cell.y) * tile_size
	var hmin: float = 1e9
	var hmax: float = -1e9
	for dx in [0.0, tile_size]:
		for dz in [0.0, tile_size]:
			var q: Vector3 = _grid_query(x0 + dx, z0 + dz)
			var wy: float = _grid_world_y(q.x)
			hmin = minf(hmin, wy)
			hmax = maxf(hmax, wy)
	var center := Vector3(cx, (hmin + hmax) * 0.5 + 0.6, cz)
	var e := Vector3(tile_size * 0.5, (hmax - hmin) * 0.5 + 1.4, tile_size * 0.5)
	for p: Vector4 in _cull_planes:
		var n := Vector3(p.x, p.y, p.z)
		var mn: float = n.dot(center) + p.w \
			- (absf(n.x) * e.x + absf(n.y) * e.y + absf(n.z) * e.z)
		if mn < 0.0:
			return false
	return true


func _camera_pos() -> Vector3:
	var cam: Camera3D = get_viewport().get_camera_3d()
	if cam == null:
		return Vector3(terrain_rect.position.x + terrain_rect.size.x * 0.5, 0.0,
			terrain_rect.position.y + terrain_rect.size.y * 0.5)
	return cam.global_position


func _cache_signature() -> String:
	var ws: int = 0
	var wp: String = ""
	var wv: float = 1.0
	if world != null and is_instance_valid(world):
		ws = world.seed
		wp = str(world.preset)
		wv = world.vertical_exaggeration
	# 注意：不能用 world._generation_count —— 环带流式加载每次都会 +1，
	# 但地形定义没变（_sample_h 缺环时回退解析高度，值一致）。用它会导致
	# 每次移动都误判缓存过期，正是 P9 要修的“重新加载”问题。
	return "%d|%s|%.4f|%d|%.1f|%.1f|%.1f|%.1f|%.1f|%d|%d|%d|%d" % [
		ws, wp, wv, seed, tile_size, radius, lod_near, lod_mid, lod_far,
		int(preview_density * 100.0), int(use_l1_blade), decimation_mode,
		int(quota_mode)]


func _reset_cache() -> void:
	_cache.clear()
	_cell_pack.clear()
	for cell: Vector2i in _cell_slots.keys():
		for slot: int in (_cell_slots[cell]["slots"] as PackedInt32Array):
			_free_slots[(_cell_slots[cell]["tier"] as int)].append(slot)
	_cell_slots.clear()
	_cache_order.clear()
	_cache_hits = 0
	_cache_misses = 0
	_slot_reuse = 0
	for t in range(TIER_COUNT):
		_tier_write[t] = 0
		_free_slots[t] = PackedInt32Array()
		# 缓冲保留（容量不缩），只把可见实例清零；新格会覆盖自己那几行。
		_tier_dirty[t] = true
		_mm[t].visible_instance_count = 0
	# seed/preset 变了：旧格不是同一地形定义，禁止边条复用，整格重建。
	_grid_prev_rect = Rect2()
	_grid_prev_n = 0
	_grid_safe_rect = Rect2()
	_hg_prev = PackedFloat32Array()
	_rd_prev = PackedFloat32Array()
	_rg_prev = PackedFloat32Array()
	# 地形定义变了：急件托管的 cell 也全部作废，下次跨格重来
	_near_center = Vector2i(99999, 99999)
	_near_task_id = -1
	_near_cells.clear()
	_near_slots.clear()
	_near_write = 0
	_near_dirty = false
	if _near_mm != null:
		_near_mm.visible_instance_count = 0
	_near_job.clear()
	_near_task_job.clear()
	_near_task_out.clear()
	_near_waiting.clear()
	# GPU 层：旧 seed/定义下的密度缓存与环带纹理作废，网格重传前先隐藏，避免错高度。
	if _gpu_on:
		if _gpu_dense_mutex != null:
			_gpu_dense_mutex.lock()
			_gpu_dense_cells.clear()
			_gpu_dense_version += 1
			_gpu_dense_target = Vector2i(99999, 99999)
			_gpu_dense_seed = -1
			_gpu_dense_mutex.unlock()
			_gpu_dense_sem.post()
		_gpu_cam_cell = Vector2i(99999, 99999)
		_gpu_ring_origin = Vector2i(99999, 99999)
		_gpu_ring_missing = GPU_RING_CELLS
		_gpu_ring_instances = 0
		_gpu_ready = false
		_gpu_check_visible()
	_grid_dirty = true


func _tier_for(cell: Vector2i) -> int:
	var gap: float = Vector2(
		float(maxi(absi(cell.x - _center.x) - 1, 0)),
		float(maxi(absi(cell.y - _center.y) - 1, 0))).length() * tile_size
	if gap <= lod_near:
		return 0
	if gap <= lod_mid:
		return 1
	if gap <= lod_far:
		return 2
	if gap <= radius:
		return 3
	return -1


func _start_rebuild(c: Vector2i, focus: Vector3) -> void:
	# 外部（验证工具 / 桥接层）可能在一轮还没收尾时就直接调进来。
	# 直接覆盖 _group_id 会让旧任务永远没人 wait（实测退出时报 GroupE 泄漏），
	# 所以先把上一轮跑完再开新的。
	if _busy:
		_drain_rebuild()
	var t0: int = Time.get_ticks_msec()
	# gridpre 是主线程同步开销，占满一次重建的 100~140ms（42m/s 实测），
	# 下面按段打点，别猜。
	var tp0: int = Time.get_ticks_usec()
	# freed_* 是本轮量，必须每轮清零；hits/miss/reuse 仍保持累计语义
	# （P9 回归用 stats() 的差值判命中率，清零会破坏它）。
	_freed_cells = 0
	_freed_slots = 0
	_freed_tier = 0
	_freed_out = 0
	_center = c
	_build_focus = focus
	if runtime_mode:
		_reprepare_runtime()
	var sig: String = _cache_signature()
	if sig != _cache_sig:
		_cache_sig = sig
		_reset_cache()
	_compute_cull_planes()
	var cam: Camera3D = get_viewport().get_camera_3d()
	_last_cull_fwd = (-cam.global_transform.basis.z).normalized() if cam != null else Vector3.FORWARD
	_frustum_culled = 0
	_build_cells.clear()
	var t_rep: int = Time.get_ticks_usec()
	var span: int = ceili(radius / tile_size)
	for z in range(-span, span + 1):
		for x in range(-span, span + 1):
			var cell: Vector2i = c + Vector2i(x, z)
			var dx: float = float(x) * tile_size + tile_size * 0.5
			var dz: float = float(z) * tile_size + tile_size * 0.5
			if sqrt(dx * dx + dz * dz) > radius + tile_size:
				continue
			# 脚下这一圈由近景层独占，整轮连分档都不做，避免两边各画一份。
			if _near_cells.has(cell):
				continue
			if not _cell_in_frustum(cell):
				_frustum_culled += 1
				continue
			var tier: int = _tier_for(cell)
			if tier < 0:
				continue
			# GPU 常驻环带接管 tier0：整轮不再为这 25 格做点集/打包/槽位/上传。
			if _gpu_on and tier == 0:
				continue
			_build_cells.append(cell)
			_desired[cell] = tier
	var t_span: int = Time.get_ticks_usec()
	# 归还槽位不在这里一次做完：清零是 2.3µs/株，42m/s 一轮要还 5.5 万株 = 130ms
	# 主线程卡顿（就是 gridpre 里最大那段）。这里只记「哪些格该还」，
	# 真正清零摊到后面几帧（_release_step），正好藏在等网格线程的空档里。
	_release_cells.clear()
	for cell: Vector2i in _cell_slots.keys():
		# 急件托管的格一律不许整轮动：整轮的中心可能落后好几格，
		# 它算出来的「出视野/该降档」对脚下这一圈是错的。
		if _near_cells.has(cell):
			continue
		if not _desired.has(cell):
			_freed_out += 1
			_release_cells.append(cell)
		elif int(_desired[cell]) != int(_cell_slots[cell]["tier"]):
			_freed_tier += 1
			_release_cells.append(cell)
	_release_i = 0
	# B1+B2：滑格时只丢弃边界带的打包/点集缓存。安全区内格点世界坐标未变，
	# 旧 pack 可以原样复用；不再每次跨 64m 全量重打包 2000–4000 个 cell。
	# 重建 _cache_order（不再对每个 cell 调 erase —— 那是 O(n²)，滑格帧白花几十毫秒）。
	var t_rlist: int = Time.get_ticks_usec()
	if _grid_dirty:
		var alive: Array[Vector2i] = []
		var keep: Dictionary = {}
		for cell: Vector2i in _cache_order:
			var wp := Vector2((float(cell.x) + 0.5) * tile_size,
					(float(cell.y) + 0.5) * tile_size)
			if _grid_safe_rect.has_point(wp):
				alive.append(cell)
				keep[cell] = true
			else:
				_cell_pack.erase(cell)
				_cache.erase(cell)
		_cache_order = alive
		for cell: Vector2i in _cell_pack.keys():
			if not keep.has(cell):
				_cell_pack.erase(cell)
	# 容量淘汰：只丢「这一轮已经不在视野里」的格，按先进先出。
	# 旧实现无差别 pop_front，连正在看着的格也丢；42m/s 时每轮要白重算
	# 两三百个格的点集与打包，重建从 200ms 涨到 700ms（实测），越跑越卡。
	var t_cflt: int = Time.get_ticks_usec()
	if _cache_order.size() > cache_max_cells:
		var want_drop: int = _cache_order.size() - cache_max_cells
		var alive: Array[Vector2i] = []
		for cell: Vector2i in _cache_order:
			if want_drop > 0 and not _desired.has(cell):
				_cache.erase(cell)
				_cell_pack.erase(cell)
				want_drop -= 1
			else:
				alive.append(cell)
		_cache_order = alive
	var t_evict: int = Time.get_ticks_usec()
	_busy = true
	_build_start_ms = t0
	_grid_ms = 0
	_grid_pre_ms = Time.get_ticks_msec() - t0
	_pre_rep_ms = (t_rep - tp0) / 1000
	_pre_span_ms = (t_span - t_rep) / 1000
	_pre_rlist_ms = (t_rlist - t_span) / 1000
	_pre_cflt_ms = (t_cflt - t_rlist) / 1000
	_pre_evict_ms = (t_evict - t_cflt) / 1000
	_grid_pre_split = ""
	_grid_queue_ms = 0
	_grid_cpu_ms = 0
	_worker_ms = 0
	_merge_ms = 0
	_release_us = 0
	# 阶段 1 = 等网格线程 + 分帧归还槽位；两件事都完了才派 worker。
	_phase = 1
	_grid_id = -1
	if _grid_dirty:
		_grid_submit_us = Time.get_ticks_usec()
		_grid_id = WorkerThreadPool.add_task(Callable(self, "_grid_thread"), true, "grass_grid")


## 把「进行中的一轮」同步跑到收尾（只在外部强制重建时用，正常帧不会走这里）。
## 分帧的原意是别卡主线程；这条路是调用方自己要「立刻重来」，那就一次做完。
func _drain_rebuild() -> void:
	var guard: int = 0
	while _busy and guard < 16:
		guard += 1
		if _phase == 1:
			if _grid_id >= 0:
				WorkerThreadPool.wait_for_task_completion(_grid_id)
				_grid_ms = Time.get_ticks_msec() - _build_start_ms
				_grid_id = -1
				_gpu_upload_grid()
			_release_step(0)
			_after_release()
		elif _phase == 2:
			WorkerThreadPool.wait_for_group_task_completion(_group_id)
			_worker_ms = Time.get_ticks_msec() - _build_start_ms - _grid_ms
			_merge_begin()
		elif _phase == 3:
			_merge_step(0)
		else:
			break
	_busy = false
	_phase = 0


## 归还槽位的一步：在预算内清零 + 入自由栈。返回是否已还完。
## 放在等网格线程的空档里做，所以不额外增加一轮重建的墙钟时间。
func _release_step(budget_us: int) -> bool:
	if _release_i >= _release_cells.size():
		return true
	var t0: int = Time.get_ticks_usec()
	var budget: int = budget_us if budget_us > 0 else (1 << 30)
	while _release_i < _release_cells.size():
		if Time.get_ticks_usec() - t0 >= budget:
			_release_us += Time.get_ticks_usec() - t0
			return false
		_free_cell(_release_cells[_release_i])
		_release_i += 1
	_release_us += Time.get_ticks_usec() - t0
	return true


## 归还完 + 网格线程到齐之后：算出这轮要重算哪些格，再派给 worker。
## 必须在归还之后 —— 判断「命中缓存」看的是归还后的 _cell_slots。
func _after_release() -> void:
	var tw: int = Time.get_ticks_usec()
	_work_items.clear()
	_gen += 1
	for cell: Vector2i in _build_cells:
		var tier: int = int(_desired[cell])
		var slot: Dictionary = _cell_slots.get(cell, {})
		if not slot.is_empty() and int(slot["tier"]) == tier:
			_cache_hits += 1
			continue
		var packs: Dictionary = _cell_pack.get(cell, {})
		if packs.has(tier):
			_cache_hits += 1
		else:
			_cache_misses += 1
			_work_items.append(cell)
	_pre_work_ms = (Time.get_ticks_usec() - tw) / 1000
	_grid_pre_split = "rep=%d span=%d rel=%d cflt=%d evict=%d work=%d release=%.1f" % [
		_pre_rep_ms, _pre_span_ms, _pre_rlist_ms, _pre_cflt_ms, _pre_evict_ms,
		_pre_work_ms, float(_release_us) / 1000.0]
	_launch_workers()


func _grid_thread() -> void:
	var enter_us: int = Time.get_ticks_usec()
	_grid_queue_ms = (enter_us - _grid_submit_us) / 1000
	if runtime_mode:
		var h0: int = Time.get_ticks_usec()
		_build_height_grid()
		_hg_cpu_ms = (Time.get_ticks_usec() - h0) / 1000
		var d0: int = Time.get_ticks_usec()
		_build_density_grid()
		_dg_cpu_ms = (Time.get_ticks_usec() - d0) / 1000
		# 旧格已用完，释放峰值内存；下一轮滑格会重新快照。
		_hg_prev = PackedFloat32Array()
		_rd_prev = PackedFloat32Array()
		_rg_prev = PackedFloat32Array()
	_grid_cpu_ms = (Time.get_ticks_usec() - enter_us) / 1000
	if _gpu_on:
		_gpu_pack_grid_payload()
	_grid_dirty = false


func _launch_workers() -> void:
	_worker_out = []
	_worker_cache = []
	_worker_point_ms = []
	_worker_pack_ms = []
	var n: int = clampi(worker_count, 1, 16)
	for wi in range(n):
		_worker_out.append([])
		_worker_cache.append({})
		_worker_point_ms.append(0)
		_worker_pack_ms.append(0)
	_phase = 2
	_group_id = WorkerThreadPool.add_group_task(Callable(self, "_worker_generate"), n)


func _worker_generate(wi: int) -> void:
	var out: Array = _worker_out[wi]
	var pc: Dictionary = _worker_cache[wi]
	var n: int = clampi(worker_count, 1, 16)
	var i: int = wi
	var point_ms: int = 0
	var pack_ms: int = 0
	while i < _work_items.size():
		var cell: Vector2i = _work_items[i]
		var tier: int = int(_desired.get(cell, -1))
		if tier >= 0:
			# 仍按目标档打包：远 tier 的点集本来就已抽稀，打包完整 tier0 会
			# 把总计算量放大数倍（实测 2.3s→3.7s）。点集复用由 _chunk_points 完成。
			var pt0: int = Time.get_ticks_msec()
			var pts: PackedFloat32Array = _chunk_points(cell, tier, pc)
			point_ms += Time.get_ticks_msec() - pt0
			var pk0: int = Time.get_ticks_msec()
			var pack: PackedFloat32Array = _pack_points(cell, tier, pts)
			pack_ms += Time.get_ticks_msec() - pk0
			out.append([cell, tier, pack])
		i += n
	_worker_point_ms[wi] = point_ms
	_worker_pack_ms[wi] = pack_ms


## 把某 cell 的点集打包成 16 floats/株（不触碰共享 MultiMesh，worker 安全）。
func _pack_points(cell: Vector2i, tier: int, pts: PackedFloat32Array,
		ctx: Dictionary = {}) -> PackedFloat32Array:
	var cap: int = _caps[tier]
	# 急件通道在 worker 里打包，用启动时的网格快照，避免读到一半被格重建改写。
	var hg: PackedFloat32Array = ctx.get("hg", _hg_data)
	var hn: int = int(ctx.get("hn", _hg_cur_n))
	var rg: PackedFloat32Array = ctx.get("rg", _rg_data)
	var rn: int = int(ctx.get("rn", _rd_n))
	var rect: Rect2 = ctx.get("rect", terrain_rect)
	var count: int = mini(pts.size() / 2, cap)
	var pack := PackedFloat32Array()
	pack.resize(count * FLOATS_PER)
	var written: int = 0
	for i in range(0, pts.size(), 2):
		if written >= cap:
			break
		if preview_density < 0.999:
			var kx: int = int(floor(pts[i]))
			var kz: int = int(floor(pts[i + 1]))
			if TerrainKernel.hash2(kx + 17, kz - 31, seed + 77) > preview_density:
				continue
		var wx: float = pts[i]
		var wz: float = pts[i + 1]
		# P2-2：姿态/色调必须只依赖世界坐标 + seed。旧版用点序号 i 与 cell 组合，
		# 同一株草在 tier0/tier1 的 i 不同（前缀抽稀），切层就会换朝向/高度/色调。
		var kx: int = int(round(wx * 10.0))
		var kz: int = int(round(wz * 10.0))
		var q: Vector3 = _grid_query_hg(wx, wz, hg, hn, rect)
		var h: float = _grid_world_y(q.x)
		var up: Vector3 = Vector3(q.y, 1.0, q.z).normalized()
		var tilt_x: float = (TerrainKernel.hash2(kx + 17, kz - 31, seed + 21) - 0.5) * 0.42
		var tilt_z: float = (TerrainKernel.hash2(kx - 11, kz + 9, seed + 22) - 0.5) * 0.42
		up = (up + Vector3(tilt_x, 0.0, tilt_z)).normalized()
		var yaw: float = TerrainKernel.hash2(kx * 7 + kz, kx - kz * 3, seed + 23) * TAU
		var right: Vector3 = Vector3.RIGHT - up * up.x
		if right.length_squared() < 0.0001:
			right = Vector3.FORWARD - up * up.z
		right = right.normalized().rotated(up, yaw)
		var forward: Vector3 = up.cross(right).normalized()
		var growth: float = _rt_sample_hg(rg, wx, wz, rn, rect) if height_coupling else 1.0
		var s: float = (0.8 + TerrainKernel.hash2(kx + 101, kz * 3 - 17, seed + 24) * 0.4) * growth
		var b: int = written * FLOATS_PER
		pack[b] = right.x
		pack[b + 1] = right.y
		pack[b + 2] = right.z
		pack[b + 3] = up.x * s
		pack[b + 4] = up.y * s
		pack[b + 5] = up.z * s
		pack[b + 6] = forward.x
		pack[b + 7] = forward.y
		pack[b + 8] = forward.z
		pack[b + 9] = wx
		pack[b + 10] = h
		pack[b + 11] = wz
		pack[b + 12] = TerrainKernel.hash2(kx + 5, kz * 13, seed + 25)
		pack[b + 13] = TerrainKernel.hash2(kx + 9, kz * 17, seed + 26)
		# B1：绝对世界坐标。旧版相对 terrain_rect 的偏移会在滑格时整体漂移，
		# 导致 shader 的 v_world 与复用 pack 不一致；field_origin 已固定为原点。
		pack[b + 14] = wx
		pack[b + 15] = wz
		written += 1
	pack.resize(written * FLOATS_PER)
	return pack


## 把一株实例写进某个槽位。pack 是列主序（right / up*s / forward + pos + custom），
## 缓冲是行主序（MultiMesh.buffer 的 3 行 + 平移 + 自定义数据），这里转置一次。
func _write_slot(tier: int, slot: int, pack: PackedFloat32Array, src: int) -> void:
	var buf: PackedFloat32Array = _tier_buf[tier]
	var dst: int = slot * FLOATS_PER
	buf[dst] = pack[src]
	buf[dst + 1] = pack[src + 3]
	buf[dst + 2] = pack[src + 6]
	buf[dst + 3] = pack[src + 9]
	buf[dst + 4] = pack[src + 1]
	buf[dst + 5] = pack[src + 4]
	buf[dst + 6] = pack[src + 7]
	buf[dst + 7] = pack[src + 10]
	buf[dst + 8] = pack[src + 2]
	buf[dst + 9] = pack[src + 5]
	buf[dst + 10] = pack[src + 8]
	buf[dst + 11] = pack[src + 11]
	buf[dst + 12] = pack[src + 12]
	buf[dst + 13] = pack[src + 13]
	buf[dst + 14] = pack[src + 14]
	buf[dst + 15] = pack[src + 15]
	_tier_dirty[tier] = true


## 容量不够就按 1.6 倍长（封顶 _caps[t]）。注意改 instance_count 会让驱动重分配
## 整块实例缓冲，所以标记脏、本帧整块重传一次，不能只补新增的那几行。
func _grow_tier(tier: int, need: int) -> void:
	if need <= _tier_cap[tier]:
		return
	var cap: int = mini(maxi(int(float(_tier_cap[tier]) * 1.6) + 512, need), _caps[tier])
	if cap <= _tier_cap[tier]:
		return
	_tier_cap[tier] = cap
	_tier_buf[tier].resize(cap * FLOATS_PER)
	_mm[tier].instance_count = cap
	_mm[tier].visible_instance_count = _tier_write[tier]
	_tier_dirty[tier] = true


## 归还一格的槽位：一轮批量清零 + 一次 append_array。
## 旧版是「每株调一次 _zero_slot()、每株往自由栈 append 一次」，实测 2.3µs/株；
## 42m/s 时一轮要还 5.5 万株 = 130ms 主线程卡顿（就是 gridpre 里最大的那段）。
func _free_cell(cell: Vector2i) -> void:
	var slot: Dictionary = _cell_slots.get(cell, {})
	if slot.is_empty():
		return
	var tier: int = int(slot["tier"])
	var slots: PackedInt32Array = slot["slots"]
	_freed_cells += 1
	_freed_slots += slots.size()
	var buf: PackedFloat32Array = _tier_buf[tier]
	for i in range(slots.size()):
		var o: int = slots[i] * FLOATS_PER
		# 基向量全零 = 退化三角形，不参与渲染（仍是原有的「空槽位」约定）
		buf[o] = 0.0
		buf[o + 1] = 0.0
		buf[o + 2] = 0.0
		buf[o + 3] = 0.0
		buf[o + 4] = 0.0
		buf[o + 5] = 0.0
		buf[o + 6] = 0.0
		buf[o + 7] = 0.0
		buf[o + 8] = 0.0
		buf[o + 9] = 0.0
		buf[o + 10] = 0.0
		buf[o + 11] = 0.0
	if not slots.is_empty():
		_tier_dirty[tier] = true
	_free_slots[tier].append_array(slots)
	_cell_slots.erase(cell)


func _alloc_slots(tier: int, count: int) -> PackedInt32Array:
	var out := PackedInt32Array()
	var free: PackedInt32Array = _free_slots[tier]
	while out.size() < count and not free.is_empty():
		var s: int = free[free.size() - 1]
		free.remove_at(free.size() - 1)
		out.append(s)
		_slot_reuse += 1
	while out.size() < count and _tier_write[tier] < _caps[tier]:
		if _tier_write[tier] >= _tier_cap[tier]:
			_grow_tier(tier, _tier_write[tier] + 1)
			if _tier_write[tier] >= _tier_cap[tier]:
				break     # 到顶了（_caps 上限），返回不足的那部分
		out.append(_tier_write[tier])
		_tier_write[tier] += 1
	return out


## 合并第一步：把 worker 产物收进来，排好「之后每帧逐格写」的队列。
## 收产物只是搬数组引用，很轻；真正的钱花在逐格分配槽位 + 转置写缓冲上（下面 _merge_step）。
func _merge_begin() -> void:
	for wi in range(_worker_out.size()):
		var out: Array = _worker_out[wi]
		for rec: Array in out:
			var cell: Vector2i = rec[0]
			var tier: int = int(rec[1])
			var pack: PackedFloat32Array = rec[2]
			var by_tier: Dictionary = _cell_pack.get(cell, {})
			by_tier[tier] = pack
			_cell_pack[cell] = by_tier
			var pc: Dictionary = _worker_cache[wi]
			if pc.has(cell):
				if not _cache.has(cell):
					_cache_order.append(cell)
				_cache[cell] = pc[cell]
	# 按档分桶：先写清晰档、再远档，视觉上是「由近到远一格格亮起来」。
	# 桶内保持 row-major 扫描序，不做排序 —— 排序本身也是主线程开销。
	var q0: Array[Vector2i] = []
	var q1: Array[Vector2i] = []
	var q2: Array[Vector2i] = []
	var q3: Array[Vector2i] = []
	_merge_total = 0
	for cell: Vector2i in _build_cells:
		var tier: int = int(_desired[cell])
		var slot: Dictionary = _cell_slots.get(cell, {})
		if not slot.is_empty() and int(slot["tier"]) == tier:
			_merge_total += (slot["slots"] as PackedInt32Array).size()
			continue
		match tier:
			0: q0.append(cell)
			1: q1.append(cell)
			2: q2.append(cell)
			_: q3.append(cell)
	_merge_queue.clear()
	_merge_queue.append_array(q0)
	_merge_queue.append_array(q1)
	_merge_queue.append_array(q2)
	_merge_queue.append_array(q3)
	_merge_i = 0
	_prune_keys = _cell_pack.keys()
	_prune_i = 0
	_merge_frames = 0
	_merge_us = 0
	_merge_one_max_us = 0
	_merge_prune_us = 0
	_prune_max_us = 0
	_phase = 3


## 合并一步：在 budget_us 内逐格落位，再顺手做缓存淘汰，然后返回是否已收尾。
## 整格为单位落位：_cell_slots 里不会出现「分配了一半」的中间态。
func _merge_step(budget_us: int) -> bool:
	var t0: int = Time.get_ticks_usec()
	# budget<=0 = 不分帧（一次合完，留着做 A/B 对照）
	var budget: int = budget_us if budget_us > 0 else (1 << 30)
	while _merge_i < _merge_queue.size():
		if Time.get_ticks_usec() - t0 >= budget:
			break
		var tm: int = Time.get_ticks_usec()
		_merge_one(_merge_queue[_merge_i])
		var d1: int = Time.get_ticks_usec() - tm
		if d1 > _merge_one_max_us:
			_merge_one_max_us = d1
		_merge_i += 1
	var tp: int = Time.get_ticks_usec()
	while _prune_i < _prune_keys.size():
		if Time.get_ticks_usec() - t0 >= budget:
			break
		var old: Vector2i = _prune_keys[_prune_i]
		_prune_i += 1
		# 只是被视锥剔掉、但仍在半径内的格不能丢：下一轮多半又进来了，
		# 丢了就得整套重新生成（点集 + 打包），那是 42m/s 下最大的白工来源。
		if _desired.has(old):
			continue
		if _gap_to(old, _center) <= radius:
			continue
		_cell_pack.erase(old)
	var dp: int = Time.get_ticks_usec() - tp
	_merge_prune_us += dp
	if dp > _prune_max_us:
		_prune_max_us = dp
	_merge_us += Time.get_ticks_usec() - t0
	_merge_frames += 1
	if _merge_i < _merge_queue.size() or _prune_i < _prune_keys.size():
		return false
	_merge_finish()
	return true


## 一格落位：归还旧槽位 → 分配新槽位 → 整格写进缓冲。
func _merge_one(cell: Vector2i) -> void:
	var tier: int = int(_desired.get(cell, -1))
	if tier < 0:
		return
	var slot: Dictionary = _cell_slots.get(cell, {})
	# 急件在 worker 跑动期间可能已经把这一格升成清晰档：别拿本轮旧快照把它降回去，
	# 否则会「升档→降档→再升档」反复搬运。
	if _near_cells.has(cell) and not slot.is_empty() and int(slot["tier"]) == 0:
		_merge_total += (slot["slots"] as PackedInt32Array).size()
		return
	# 档位在本轮期间被改过（急件插队）：旧槽位必须先归还，
	# 否则 _cell_slots 被覆盖后那些槽位既没实例也没人回收。
	if not slot.is_empty():
		_free_cell(cell)
	var by_tier: Dictionary = _cell_pack.get(cell, {})
	if not by_tier.has(tier):
		return
	var pack: PackedFloat32Array = by_tier[tier]
	var n: int = pack.size() / FLOATS_PER
	var slots: PackedInt32Array = _alloc_slots(tier, n)
	if slots.size() < n:
		return
	_cell_slots[cell] = {"tier": tier, "slots": slots}
	_merge_total += n
	for k in range(n):
		_write_slot(tier, slots[k], pack, k * FLOATS_PER)


## 收尾：一次整体生效（总株数、可见实例数），并打印本轮重建日志。
func _merge_finish() -> void:
	_desired.clear()
	_merge_queue.clear()
	_prune_keys = []
	_total = _merge_total
	for t in range(TIER_COUNT):
		_mm[t].visible_instance_count = _tier_write[t]
	_phase = 0
	_busy = false
	_merge_ms = int(_merge_us / 1000)
	_last_ms = Time.get_ticks_msec() - _build_start_ms
	var pt_ms: int = 0
	var pk_ms: int = 0
	for ms: int in _worker_point_ms:
		pt_ms += ms
	for ms: int in _worker_pack_ms:
		pk_ms += ms
	print("GRASS rebuild done cells=", _build_cells.size(), " total=", _total,
			" tiers=", str([_tier_write[0], _tier_write[1],
					_tier_write[2], _tier_write[3]]),
			" hits=", _cache_hits, " miss=", _cache_misses,
			" reuse=", _slot_reuse, " ms=", _last_ms,
			" grid=", _grid_ms, " worker=", _worker_ms,
			" point=", pt_ms, " pack=", pk_ms, " merge=", _merge_ms,
			" mergeframes=", _merge_frames,
			" merge1max=", "%.1f" % (float(_merge_one_max_us) / 1000.0),
			" prune=", "%.1f" % (float(_merge_prune_us) / 1000.0), "/", "%.1f" % (float(_prune_max_us) / 1000.0), " nk=", _prune_keys.size(),
			" gridpre=", _grid_pre_ms, " presplit=[", _grid_pre_split, "]", " gridq=", _grid_queue_ms,
			" gridcpu=", _grid_cpu_ms,
			" hg=", _hg_cpu_ms, " dg=", _dg_cpu_ms,
			" hgnew=", _hg_new_pts, " hgreuse=", _hg_reuse_pts,
			" dgnew=", _dg_new_pts, " dgreuse=", _dg_reuse_pts,
			" hgfall=", _hg_fallback, " rings=[", _grid_rings, "]",
			" wctr=", _grid_world_ctr,
			" freed_cells=", _freed_cells, " freed_slots=", _freed_slots,
			" (tier=", _freed_tier, " out=", _freed_out, ")",
			" near=", _near_cells.size(), " nearnew=", _near_built,
			" nearms=", "%.1f" % _near_ms, " nrapp=", _near_applied, " nrtask=", "%.1f" % _near_task_ms, " nrwrite=", _near_write, " nrwait=", _near_waiting.size(), " nrflush=", "%.2f" % (float(_near_flush_us) / 1000.0),
			" cap=", str(_tier_cap), " flush=", "%.2f" % (float(_flush_us) / 1000.0))


func _world_applied_this_frame() -> bool:
	return world != null and is_instance_valid(world) \
			and int(world.get("_apply_frame")) == Engine.get_process_frames()


## 整块提交：每档每帧最多一次 `buffer =`，本质是一次 memcpy + 一次 AABB 更新。
## 没有队列、没有积压、没有「搬不完」——上一版卡在 5µs/株的逐实例接口上。
## tier0 先走（脚下清晰草），预算用尽就留到下一帧，反正一帧最多四块。
func _flush_tiers() -> void:
	if flush_budget_us <= 0:
		return
	# 合并期间不提交：整块提交的代价按「档容量」算（tier1 约 6MB 一次），
	# 逐帧提交等于每帧重传几份满档缓冲，比原来一次合完再传贵得多。
	# 画面也不吃亏：缓冲没提交时显卡上还是上一轮的数据，草不会消失。
	# 合并收尾那帧 _phase 已经回到 0，这里自然就提交一次。
	if _phase == 3 or _phase == 1:
		return
	# 与地形整批切环错开一帧：切环主线程 5ms + 整档缓冲上传 5~7ms 叠在同一帧
	# 就是冲刺时偶发的 20ms+ 顿挫；草延迟 16ms 上屏肉眼无感。
	if _world_applied_this_frame():
		return
	var t0: int = Time.get_ticks_usec()
	for tier in range(TIER_COUNT):
		if tier > 0 and Time.get_ticks_usec() - t0 > flush_budget_us:
			break
		if not _tier_dirty[tier]:
			continue
		if _tier_cap[tier] <= 0:
			# GPU 档接管后 tier0 容量恒为 0：没有东西要传，但别让脏标志永远挂着
			# （截图/回归工具的 dirty 计数会一直等它清零）。
			_tier_dirty[tier] = false
			continue
		_mm[tier].buffer = _tier_buf[tier]
		_tier_dirty[tier] = false
	_flush_us = Time.get_ticks_usec() - t0


## 近景层整块提交：每格打包线程已经产出 MultiMesh 的行主序块，这里按 C 速度
## append_array 拼成整块（主线程零逐株操作），再一次 `buffer =` 推给显卡。
func _near_flush() -> void:
	if not _near_dirty or _near_mm == null:
		return
	if _world_applied_this_frame():
		return
	var t0: int = Time.get_ticks_usec()
	var pack := PackedFloat32Array()
	for cell: Vector2i in _near_slots.keys():
		pack.append_array(_near_slots[cell] as PackedFloat32Array)
	var n: int = pack.size() / FLOATS_PER
	# buffer 长度必须正好等于 instance_count * 16；容量按 1.5 倍长，只增不减。
	if n > _near_cap:
		_near_cap = maxi(n, _near_cap + (_near_cap >> 1))
		_near_mm.instance_count = _near_cap
	pack.resize(_near_cap * FLOATS_PER)
	_near_mm.buffer = pack
	_near_mm.visible_instance_count = n
	_near_write = n
	_near_dirty = false
	_near_flush_us = Time.get_ticks_usec() - t0


## 相机跨到新格时把「脚下一圈」单独补齐，不等整轮重建。
## 这是本文件里唯一按相机实时位置（而不是重建中心）工作的逻辑。
## 打包（每格上千株的姿态/哈希）必须交给独立 worker：实测在主线程直接打包会被
## 整轮的 4 个 worker 挤到 10 倍慢（约 15ms/格），一次跨格就能吃掉 60~100ms。
func _near_step(focus: Vector3) -> void:
	if not near_fastlane or not runtime_mode:
		return
	if _hg_data.is_empty():
		return   # 还没有高度格：下一帧再来
	if _last_ms <= 0:
		return   # 第一轮还没落地：让整轮把起点铺好，急件只做增量，否则开局要卡一下
	var c: Vector2i = Vector2i(floori(focus.x / tile_size), floori(focus.z / tile_size))
	if c == _near_center:
		return
	var t0: int = Time.get_ticks_usec()
	_near_ms = 0.0
	# 预取：把圈往前再铺一圈，只铺在行进方向上。高速度下（60m/s 一格只有 0.13s）
	# 光等「进了圈再建」来不及，往前一格才有第二拍的余量。
	if _near_center.x != 99999:
		_near_dir = _near_dir * 0.6 + Vector2(c - _near_center) * 0.4
	var lead := Vector2i.ZERO
	if absf(_near_dir.x) > 0.35:
		lead.x = signi(_near_dir.x)
	if absf(_near_dir.y) > 0.35:
		lead.y = signi(_near_dir.y)
	var want: Dictionary = _near_set_for(c)
	if lead != Vector2i.ZERO:
		for k: Vector2i in _near_set_for(c + lead).keys():
			want[k] = true
	# 离开脚下这一圈：只撤托管，槽位留给远系统自己按距离重分档。
	for cell: Vector2i in _near_cells.keys():
		if want.has(cell):
			continue
		_near_release(cell)   # 出圈即还槽位：留着不还会让近景缓冲无限涨
		_near_cells.erase(cell)
		_near_waiting.erase(cell)
		if _cell_slots.has(cell):
			_free_cell(cell)  # 近景层不管了，后面由整轮按距离重新分档
	var built: int = 0
	for cell: Vector2i in want.keys():
		if _near_cells.has(cell):
			continue
		_near_cells[cell] = true
		if _cell_slots.has(cell):
			_free_cell(cell)   # 整轮那边可能已经画了一份，交接给近景层，避免叠两层
		if _near_try_ready(cell):
			built += 1
		else:
			_near_enqueue(cell)
	_near_center = c
	_near_built = built
	_near_ms = float(Time.get_ticks_usec() - t0) / 1000.0
	_near_launch()


## 每帧自检：急件圈里的格只要不是清晰档就补回来。
## 必须每帧跑——整轮的快照可能比相机落后好几格，它会把脚下这格降成稀档，
## 而急件只在「刚进圈」时建一次，不补就再也回不来了（42m/s 实测 t2=22%）。
func _near_verify() -> void:
	if not near_fastlane or not runtime_mode or _near_cells.is_empty():
		return
	for cell: Vector2i in _near_cells.keys():
		if _near_slots.has(cell):
			continue
		if _near_try_ready(cell):
			_near_built += 1
		else:
			_near_enqueue(cell)
	_near_launch()


func _near_set_for(c: Vector2i) -> Dictionary:
	var out: Dictionary = {}
	var span: int = int(ceili((near_radius_m + tile_size) / tile_size))
	for z in range(-span, span + 1):
		for x in range(-span, span + 1):
			var cell: Vector2i = c + Vector2i(x, z)
			if _gap_to(cell, c) <= near_radius_m:
				out[cell] = true
	return out


## gap 定义与 _tier_for 完全一致：切比雪夫距离 -1 格，再乘格距。
func _gap_to(cell: Vector2i, c: Vector2i) -> float:
	return Vector2(
		float(maxi(absi(cell.x - c.x) - 1, 0)),
		float(maxi(absi(cell.y - c.y) - 1, 0))).length() * tile_size


## 能立刻给结果的两条快路：近景层已经建好，或者整轮那边的打包缓存还在（转置一次即可）。
func _near_try_ready(cell: Vector2i) -> bool:
	if _near_slots.has(cell):
		return true
	var by_tier: Dictionary = _cell_pack.get(cell, {})
	if by_tier.has(0):
		return _near_store(cell, _pack_to_rows(by_tier[0]))
	return false


## 要新建的格只记编号：点集与打包都在 worker 里做（主线程算一次要 ~4ms）。
func _near_enqueue(cell: Vector2i) -> void:
	if _near_waiting.has(cell):
		return
	_near_waiting[cell] = true
	_near_job.append(cell)
	# 离相机近的排前面：打包线程按顺序做，脚下那一格要先出来
	var c: Vector2i = _near_center
	_near_job.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return _gap_to(a, c) < _gap_to(b, c))


func _near_launch() -> void:
	if _near_task_id >= 0 or _near_job.is_empty():
		return
	if _hg_data.is_empty():
		return
	# 网格线程正在原地改写 _hg_data/_rg_data（resize + 填充）：这时 duplicate 快照会
	# 读到半截数组（实测 Out of bounds，甚至段错误）。等它写完再开急件批。
	if _phase == 1 and _grid_id >= 0 and not WorkerThreadPool.is_task_completed(_grid_id):
		return
	# 网格快照：整轮重建会改 _hg_data/_rg_data/terrain_rect，急件在 worker 里
	# 必须看一份不动的副本，否则会读越界（实测报过 Out of bounds）。
	# 快照跟批任务一起在锁内交接：线程只从 _near_t_ctx 取，主线程不并发改它。
	var ctx: Dictionary = {
		"hg": _hg_data.duplicate(),
		"hn": _hg_cur_n,
		"rg": _rg_data.duplicate(),
		"rn": _rd_n,
		"rect": terrain_rect,
	}
	_near_task_job = _near_job
	_near_job = []
	_near_task_us = Time.get_ticks_usec()
	_near_mutex.lock()
	_near_t_in = _near_task_job
	_near_t_ctx = ctx
	_near_mutex.unlock()
	_near_task_id = 1        # 有批在飞
	_near_sem.post()


## 专用线程主循环：拿一批格 -> 生成点集 + 打包 + 转成 MultiMesh 行主序块 -> 交给主线程。
## 转置也放在这里：主线程只收成品引用，不再逐株搬 16 个 float。
func _near_thread_loop() -> void:
	while true:
		_near_sem.wait()
		_near_mutex.lock()
		if _near_quit:
			_near_mutex.unlock()
			return
		var batch: Array = _near_t_in
		_near_t_in = []
		var ctx: Dictionary = _near_t_ctx
		_near_t_ctx = {}
		_near_mutex.unlock()
		# 逐格回传：不攒成一批，脚下那一格算完就能被主线程取走（高速度下差好几帧）
		for cell: Vector2i in batch:
			# 不碰 _cache（主线程可能正在写），直接解析生成清晰档点集
			var pts: PackedFloat32Array = _runtime_chunk_points(cell, 0, {})
			if pts.is_empty():
				continue
			var pcol: PackedFloat32Array = _pack_points(cell, 0, pts, ctx)
			if pcol.is_empty():
				continue
			var made: Array = [cell, _pack_to_rows(pcol)]
			_near_mutex.lock()
			_near_t_out.append(made)
			_near_mutex.unlock()


## 主线程收货：只存成品引用 + 标脏，零逐株拷贝。
func _near_collect() -> void:
	if _near_task_id < 0:
		return
	_near_mutex.lock()
	var done: Array = _near_t_out
	var busy: bool = not _near_t_in.is_empty()
	_near_t_out = []
	_near_mutex.unlock()
	if done.is_empty() and busy:
		return
	_near_task_id = -1
	if not done.is_empty():
		_near_task_ms = float(Time.get_ticks_usec() - _near_task_us) / 1000.0
	var applied: int = 0
	for rec: Array in done:
		var cell: Vector2i = rec[0]
		_near_waiting.erase(cell)
		if not _near_cells.has(cell):
			continue                    # 已经跑出近景圈，结果作废
		if _near_store(cell, rec[1]):
			applied += 1
	_near_task_job = []
	if applied > 0:
		_near_built += applied
		_near_launch()


## 收下一格的行主序实例块（打包线程已排好 MultiMesh 布局）。返回是否真的建了这一格。
func _near_store(cell: Vector2i, rows: PackedFloat32Array) -> bool:
	if rows.is_empty():
		_near_fail += 1
		return false
	if _near_slots.has(cell):
		return true                     # 已经有了
	_near_slots[cell] = rows
	_near_dirty = true
	_near_applied += 1
	return true


## 列主序 pack（right / up*s / forward + 平移 + 自定义）→ MultiMesh buffer 的行主序布局：
## 3 行基向量 (x,y,z) + 平移 + 自定义数据，每株 16 个 float。
## 长循环，只在线程里（或极少数走 _cell_pack 快路的场合）调用。
func _pack_to_rows(pack: PackedFloat32Array) -> PackedFloat32Array:
	var n: int = pack.size() / FLOATS_PER
	var rows := PackedFloat32Array()
	rows.resize(n * FLOATS_PER)
	for k in range(n):
		var s: int = k * FLOATS_PER
		rows[s] = pack[s]
		rows[s + 1] = pack[s + 3]
		rows[s + 2] = pack[s + 6]
		rows[s + 3] = pack[s + 9]
		rows[s + 4] = pack[s + 1]
		rows[s + 5] = pack[s + 4]
		rows[s + 6] = pack[s + 7]
		rows[s + 7] = pack[s + 10]
		rows[s + 8] = pack[s + 2]
		rows[s + 9] = pack[s + 5]
		rows[s + 10] = pack[s + 8]
		rows[s + 11] = pack[s + 11]
		rows[s + 12] = pack[s + 12]
		rows[s + 13] = pack[s + 13]
		rows[s + 14] = pack[s + 14]
		rows[s + 15] = pack[s + 15]
	return rows


## 某一格离开近景圈：只需撤掉引用；下次提交按剩余格重新拼块（C 速度），
## 主线程不再逐株清零。
func _near_release(cell: Vector2i) -> void:
	if _near_slots.erase(cell):
		_near_dirty = true


# ============================================================================
# P10：tier0 显卡常驻环带
#   · 固定 5×5 格环带 × 每格 1600 席位的 MultiMesh；实例矩阵恒等（零变换），
#     顶点着色器用 INSTANCE_ID + 整数 hash + 高度纹理现算每株的位置/姿态/高度。
#   · 移动只改 gpu_cam_cell uniform；实例缓冲启动上传一次，移动时 0 字节上传。
#   · 密度 n0 很贵（CoverageField.sample ≈1.6ms/格），所以专用线程按相机格
#     预取 9×9 邻域，主线程只用缓存值写一张 5×5 的配额小纹理。
# ============================================================================

func _gpu_init() -> void:
	_gpu_mat = (_mats[0] as ShaderMaterial).duplicate()
	_gpu_mat.set_shader_parameter("lod_tier", 0)
	_gpu_mat.set_shader_parameter("gpu_mode", 1.0)
	_gpu_mat.set_shader_parameter("gpu_seed", seed)
	_gpu_mat.set_shader_parameter("gpu_tile", tile_size)
	_gpu_mat.set_shader_parameter("gpu_cam_cell", Vector2(99999.0, 99999.0))
	_mats.append(_gpu_mat)
	_gpu_perm_tex = _gpu_make_perm_tex()
	_gpu_mat.set_shader_parameter("gpu_perm_tex", _gpu_perm_tex)
	# 固定实例池：40k 个恒等变换（着色器不读 MODEL_MATRIX，但引擎仍会乘它，
	# 所以必须是单位矩阵；缓冲启动时上传一次）。
	_gpu_mm = MultiMesh.new()
	_gpu_mm.transform_format = MultiMesh.TRANSFORM_3D
	_gpu_mm.use_custom_data = true
	_gpu_mm.mesh = _tier_mesh(0)
	_gpu_mm.instance_count = GPU_RING_POOL
	var buf := PackedFloat32Array()
	buf.resize(GPU_RING_POOL * FLOATS_PER)
	for i in range(GPU_RING_POOL):
		var o: int = i * FLOATS_PER
		buf[o] = 1.0          # row0.x = basis.x.x
		buf[o + 5] = 1.0      # row1.y = basis.y.y
		buf[o + 10] = 1.0     # row2.z = basis.z.z
	_gpu_mm.buffer = buf
	_gpu_mm.visible_instance_count = GPU_RING_POOL
	_gpu_node = MultiMeshInstance3D.new()
	_gpu_node.name = "Tier0_GPU"
	_gpu_node.multimesh = _gpu_mm
	_gpu_node.material_override = _gpu_mat
	_gpu_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	# 所有实例矩阵都在原点（位置由着色器算），AABB 给大包住整片地形，避免被整块剔掉。
	_gpu_node.custom_aabb = AABB(Vector3(-1.0e6, -1.0e5, -1.0e6), Vector3(2.0e6, 2.0e5, 2.0e6))
	_gpu_node.visible = false
	add_child(_gpu_node)
	_gpu_dense_mutex = Mutex.new()
	_gpu_dense_sem = Semaphore.new()
	_gpu_dense_thread = Thread.new()
	_gpu_dense_thread.start(Callable(self, "_gpu_dense_loop"))
	_gpu_ready = false


func _gpu_make_perm_tex() -> ImageTexture:
	var arr := PackedFloat32Array()
	arr.resize(MAX_PER_CELL * QUOTA_PERM_COUNT * 4)
	for p in range(QUOTA_PERM_COUNT):
		var perm: PackedInt32Array = _quota_perms[p]
		for i in range(MAX_PER_CELL):
			var o: int = (p * MAX_PER_CELL + i) * 4
			arr[o] = float(perm[i])
			arr[o + 3] = 1.0
	var img: Image = Image.create_from_data(MAX_PER_CELL, QUOTA_PERM_COUNT, false,
			Image.FORMAT_RGBAF, arr.to_byte_array())
	return ImageTexture.create_from_image(img)


func _gpu_dense_compute(cell: Vector2i, wseed: int) -> int:
	var gd: float = float(CoverageField.sample(cell.x, cell.y, wseed)["grass_density"])
	return clampi(roundi(gd * float(MAX_PER_CELL)), 0, MAX_PER_CELL)


## 密度线程：按当前相机格预取 9×9 邻域（由近到远）。相机跨格会更新 target，
## 线程在一个格算完后立刻发现并切到新 target；已算过的格直接跳过。
func _gpu_dense_loop() -> void:
	while true:
		_gpu_dense_sem.wait()
		while true:
			_gpu_dense_mutex.lock()
			if _gpu_dense_quit:
				_gpu_dense_mutex.unlock()
				return
			var target: Vector2i = _gpu_dense_target
			var wseed: int = _gpu_dense_seed
			_gpu_dense_mutex.unlock()
			if target.x == 99999:
				break
			var abort: bool = false
			for layer in range(0, GPU_PREFETCH + 1):
				if abort:
					break
				for dz in range(-layer, layer + 1):
					if abort:
						break
					for dx in range(-layer, layer + 1):
						if maxi(absi(dx), absi(dz)) != layer:
							continue
						var cell: Vector2i = target + Vector2i(dx, dz)
						_gpu_dense_mutex.lock()
						if _gpu_dense_quit:
							_gpu_dense_mutex.unlock()
							return
						if _gpu_dense_target != target or _gpu_dense_seed != wseed:
							_gpu_dense_mutex.unlock()
							abort = true
							break
						var have: bool = _gpu_dense_cells.has(cell)
						_gpu_dense_mutex.unlock()
						if have:
							continue
						var n0: int = _gpu_dense_compute(cell, wseed)
						_gpu_dense_mutex.lock()
						if _gpu_dense_target == target and _gpu_dense_seed == wseed:
							_gpu_dense_cells[cell] = n0
							_gpu_dense_version += 1
						else:
							abort = true
						_gpu_dense_mutex.unlock()
						if abort:
							break
				# 外层 dz 循环的 abort 检查在下一轮开头处理
			if abort:
				continue        # 新 target 已到：立刻重来，不用等 sem
			break               # 当前 9×9 已齐：睡到 target 再变


func _gpu_post_dense(c: Vector2i, wseed: int) -> void:
	if _gpu_dense_mutex == null:
		return
	var need: bool = false
	_gpu_dense_mutex.lock()
	if _gpu_dense_target != c or _gpu_dense_seed != wseed:
		need = true
		_gpu_dense_target = c
		_gpu_dense_seed = wseed
		# 剪掉离新 target 太远的旧格，字典大小保持在 ~百格量级。
		for k: Vector2i in _gpu_dense_cells.keys():
			if maxi(absi(k.x - c.x), absi(k.y - c.y)) > GPU_PREFETCH + 8:
				_gpu_dense_cells.erase(k)
	_gpu_dense_mutex.unlock()
	if need:
		_gpu_dense_sem.post()


## 主线程每帧：相机格变化就更新 target 与 uniform；环带纹理在跨格或有缺失格补齐时重建（400B）。
func _gpu_step(c: Vector2i, _focus: Vector3) -> void:
	if _gpu_dense_mutex == null:
		return
	var wseed: int = 0
	if world != null and is_instance_valid(world):
		wseed = int(world.seed)
	if c != _gpu_cam_cell or wseed != _gpu_dense_seed:
		_gpu_cam_cell = c
		_gpu_post_dense(c, wseed)
	if c != _gpu_ring_origin or (_gpu_ring_missing > 0 and _gpu_dense_version != _gpu_ring_version):
		_gpu_build_ring_tex(c)


func _gpu_build_ring_tex(c: Vector2i) -> void:
	var vals := PackedInt32Array()
	vals.resize(GPU_RING_CELLS)
	var unknown: int = 0
	_gpu_dense_mutex.lock()
	for idx in range(GPU_RING_CELLS):
		var dx: int = idx % GPU_RING_SIDE - GPU_RING_RADIUS
		var dz: int = idx / GPU_RING_SIDE - GPU_RING_RADIUS
		var cell: Vector2i = c + Vector2i(dx, dz)
		if _gpu_dense_cells.has(cell):
			vals[idx] = int(_gpu_dense_cells[cell])
		else:
			vals[idx] = -1
			unknown += 1
	var ver: int = _gpu_dense_version
	_gpu_dense_mutex.unlock()
	# 还没算到的格先用邻格均值过渡（首帧不会出现空洞；精确值几毫秒后到达即替换）。
	var guard: int = 0
	var left: int = unknown
	while left > 0 and guard < 8:
		guard += 1
		var changed: bool = false
		for idx in range(GPU_RING_CELLS):
			if vals[idx] >= 0:
				continue
			var dx: int = idx % GPU_RING_SIDE - GPU_RING_RADIUS
			var dz: int = idx / GPU_RING_SIDE - GPU_RING_RADIUS
			var sum: int = 0
			var cnt: int = 0
			for off: Vector2i in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
				var nx: int = dx + off.x
				var nz: int = dz + off.y
				if nx < -GPU_RING_RADIUS or nx > GPU_RING_RADIUS \
						or nz < -GPU_RING_RADIUS or nz > GPU_RING_RADIUS:
					continue
				var v: int = vals[(nz + GPU_RING_RADIUS) * GPU_RING_SIDE + (nx + GPU_RING_RADIUS)]
				if v >= 0:
					sum += v
					cnt += 1
			if cnt > 0:
				vals[idx] = int(roundi(float(sum) / float(cnt)))
				left -= 1
				changed = true
		if not changed:
			break
	var sum_all: int = 0
	var arr := PackedFloat32Array()
	arr.resize(GPU_RING_CELLS * 4)
	for idx in range(GPU_RING_CELLS):
		var n0: int = vals[idx]
		if n0 < 0:
			n0 = MAX_PER_CELL     # 极端兜底：满额显示，很快被精确值替换
		arr[idx * 4] = float(n0)
		arr[idx * 4 + 3] = 1.0
		sum_all += n0
	var img: Image = Image.create_from_data(GPU_RING_SIDE, GPU_RING_SIDE, false,
			Image.FORMAT_RGBAF, arr.to_byte_array())
	if _gpu_ring_tex == null:
		_gpu_ring_tex = ImageTexture.create_from_image(img)
		_gpu_mat.set_shader_parameter("gpu_ring_tex", _gpu_ring_tex)
	else:
		_gpu_ring_tex.update(img)
	_gpu_mat.set_shader_parameter("gpu_cam_cell", Vector2(float(c.x), float(c.y)))
	_gpu_ring_origin = c
	_gpu_ring_version = ver
	_gpu_ring_missing = unknown
	_gpu_ring_instances = sum_all


## 网格线程（WorkerThreadPool）内调用：把 65×65 高度/法线/生长格拼成 RGBAF 平铺浮点。
## 主线程等任务完成后取回上传，worker 自己绝不碰 GPU 资源。
func _gpu_pack_grid_payload() -> void:
	var n: int = _hg_cur_n
	if n < 2 or _hg_data.size() < n * n * 3:
		return
	var out := PackedFloat32Array()
	out.resize(n * n * 4)
	var src: PackedFloat32Array = _hg_data
	var rg: PackedFloat32Array = _rg_data
	var has_rg: bool = rg.size() >= n * n
	for i in range(n * n):
		var o: int = i * 4
		out[o] = src[i * 3]
		out[o + 1] = src[i * 3 + 1]
		out[o + 2] = src[i * 3 + 2]
		out[o + 3] = rg[i] if has_rg else 1.0
	_gpu_grid_payload = out
	_gpu_grid_payload_n = n
	_gpu_grid_payload_rect = terrain_rect


## 主线程：网格任务刚结束时调用（已 wait_for_task_completion，无数据竞争）。
func _gpu_upload_grid() -> void:
	if not _gpu_on:
		return
	var n: int = _gpu_grid_payload_n
	if n < 2 or _gpu_grid_payload.size() != n * n * 4:
		return
	var img: Image = Image.create_from_data(n, n, false, Image.FORMAT_RGBAF,
			_gpu_grid_payload.to_byte_array())
	if _gpu_grid_tex == null:
		_gpu_grid_tex = ImageTexture.create_from_image(img)
		_gpu_mat.set_shader_parameter("gpu_grid_tex", _gpu_grid_tex)
	else:
		_gpu_grid_tex.update(img)
	var rect: Rect2 = _gpu_grid_payload_rect
	var size_x: float = maxf(rect.size.x, 0.001)
	var size_y: float = maxf(rect.size.y, 0.001)
	_gpu_mat.set_shader_parameter("gpu_grid_origin", rect.position)
	_gpu_mat.set_shader_parameter("gpu_grid_inv",
			Vector2(float(n - 1) / size_x, float(n - 1) / size_y))
	_gpu_mat.set_shader_parameter("gpu_grid_n", float(n))
	_gpu_grid_rect = rect
	_gpu_grid_tex_n = n
	_gpu_ready = true
	_gpu_check_visible()


func _gpu_grid_covers(cell: Vector2i) -> bool:
	if _gpu_grid_rect.size.x <= 0.0 or _gpu_grid_tex_n < 2:
		return false
	# 留 3 格余量：保证该格 5×5 环带的邻居也落在网格矩形内（边缘钳位误差远离相机）。
	var p := Vector2((float(cell.x) + 0.5) * tile_size, (float(cell.y) + 0.5) * tile_size)
	return _gpu_grid_rect.grow(-tile_size * 3.0).has_point(p)


func _gpu_check_visible() -> void:
	if _gpu_node != null:
		_gpu_node.visible = _node_active and _gpu_ready


func _process(_delta: float) -> void:
	var pf: bool = profile_sections
	var p0: int = Time.get_ticks_usec() if pf else 0
	var focus: Vector3 = _camera_pos()
	var c: Vector2i = Vector2i(floori(focus.x / tile_size), floori(focus.z / tile_size))
	var cam: Camera3D = get_viewport().get_camera_3d()
	var turned: bool = false
	if cam != null and frustum_cull:
		var fwd: Vector3 = (-cam.global_transform.basis.z).normalized()
		turned = rad_to_deg(fwd.angle_to(_last_cull_fwd)) > cull_rotation_deg
	# 急件通道先跑：脚下一圈永远按相机实时位置补齐，不等整轮重建。
	# GPU 档：tier0 由常驻环带接管，这里只更新相机格/环带配额纹理。
	if _gpu_on:
		_gpu_step(c, focus)
	else:
		_near_step(focus)
	var p1: int = Time.get_ticks_usec() if pf else 0
	if (c != _center or turned) and not _busy:
		_start_rebuild(c, focus)
	var p2: int = Time.get_ticks_usec() if pf else 0
	for mat: ShaderMaterial in _mats:
		mat.set_shader_parameter("cam_pos", focus)
	if _busy:
		var tb0: int = Time.get_ticks_usec() if pf else 0
		var tb_info: String = ""
		if _phase == 1:
			# 等网格线程的同时分帧归还槽位，两件都完了才派 worker。
			var grid_done: bool = _grid_id < 0 or WorkerThreadPool.is_task_completed(_grid_id)
			var rel_done: bool = _release_step(release_budget_us)
			if grid_done and rel_done:
				var ta0: int = Time.get_ticks_usec() if pf else 0
				if _grid_id >= 0:
					WorkerThreadPool.wait_for_task_completion(_grid_id)
					_grid_ms = Time.get_ticks_msec() - _build_start_ms
					_grid_id = -1
					_gpu_upload_grid()
				var ta1: int = Time.get_ticks_usec() if pf else 0
				_after_release()
				if pf:
					var ta2: int = Time.get_ticks_usec()
					tb_info = "p1 gwait=%.1f after=%.1f" % [
						float(ta1 - ta0) / 1000.0, float(ta2 - ta1) / 1000.0]
		elif _phase == 2 and WorkerThreadPool.is_group_task_completed(_group_id):
			var tb_0: int = Time.get_ticks_usec() if pf else 0
			WorkerThreadPool.wait_for_group_task_completion(_group_id)
			var tb_1: int = Time.get_ticks_usec() if pf else 0
			_worker_ms = Time.get_ticks_msec() - _build_start_ms - _grid_ms
			# 收产物 + 起合并队列，然后当帧就先合一步，别白等一帧
			_merge_begin()
			var tb_2: int = Time.get_ticks_usec() if pf else 0
			_merge_step(merge_budget_us)
			if pf:
				var tb_3: int = Time.get_ticks_usec()
				tb_info = "p2 gwait=%.1f begin=%.1f step=%.1f" % [
					float(tb_1 - tb_0) / 1000.0, float(tb_2 - tb_1) / 1000.0,
					float(tb_3 - tb_2) / 1000.0]
		elif _phase == 3:
			var tc0: int = Time.get_ticks_usec() if pf else 0
			_merge_step(merge_budget_us)
			if pf:
				tb_info = "p3 step=%.1f" % (float(Time.get_ticks_usec() - tc0) / 1000.0)
		if pf and Time.get_ticks_usec() - tb0 > 15000:
			print("BUSY_SLOW total=%.1f %s" % [float(Time.get_ticks_usec() - tb0) / 1000.0, tb_info])
	var p3: int = Time.get_ticks_usec() if pf else 0
	if not _gpu_on:
		_near_collect()
	var p4: int = Time.get_ticks_usec() if pf else 0
	if not _gpu_on:
		_near_verify()
	var p5: int = Time.get_ticks_usec() if pf else 0
	if not _gpu_on:
		_near_flush()
	var p6: int = Time.get_ticks_usec() if pf else 0
	_flush_tiers()
	var p7: int = Time.get_ticks_usec() if pf else 0
	# 分段耗时（µs）：near_step / rebuild_start / busy(网格等+归还+合并) /
	# near_collect / near_verify / near_flush / flush_tiers / total / phase
	if pf:
		_prof_sections = PackedInt32Array([
			p1 - p0, p2 - p1, p3 - p2, p4 - p3, p5 - p4, p6 - p5, p7 - p6,
			p7 - p0, _phase, 1 if _busy else 0])


func _exit_tree() -> void:
	if _phase == 1 and _grid_id >= 0:
		WorkerThreadPool.wait_for_task_completion(_grid_id)
	if _phase == 2 and _group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(_group_id)
	if _near_thread != null and _near_thread.is_started():
		_near_mutex.lock()
		_near_quit = true
		_near_mutex.unlock()
		_near_sem.post()
		_near_thread.wait_to_finish()
		_near_thread = null
	if _gpu_dense_thread != null and _gpu_dense_thread.is_started():
		_gpu_dense_mutex.lock()
		_gpu_dense_quit = true
		_gpu_dense_mutex.unlock()
		_gpu_dense_sem.post()
		_gpu_dense_thread.wait_to_finish()
		_gpu_dense_thread = null
	_phase = 0
	_busy = false


## 把主场景色板 / 风向 / 太阳方向 / 飓风参数灌进四层草材质。只改 uniform，不触发重建。
func apply_theme(theme_name: String) -> void:
	var root_col: Color = ToonStyle.palette_color(theme_name, 1, 1) * 0.72
	var tip_col: Color = ToonStyle.palette_color(theme_name, 1, 2)
	var dry_col: Color = ToonStyle.palette_color(theme_name, 3, 1)
	var rim_col: Color = ToonStyle.theme(theme_name).get("sun_color", Color(1.0, 0.86, 0.52))
	var sun: Vector3 = ToonStyle.theme(theme_name).get("sun_dir", sun_dir)
	var wind: Vector3 = Vector3(ToonStyle.WIND_DIR.x, -0.15, ToonStyle.WIND_DIR.y)
	var p: Dictionary = ToonStyle.SHADER_PARAMS
	# P0-1：昼夜雾色随主题同步（live_bundle 非空时 theme() 自动取循环中间态）。
	for mat: ShaderMaterial in _mats:
		ToonStyle.apply_fog(mat, theme_name)
		mat.set_shader_parameter("root_color", root_col)
		mat.set_shader_parameter("tip_color", tip_col)
		mat.set_shader_parameter("dry_color", dry_col)
		mat.set_shader_parameter("rim_color", rim_col)
		mat.set_shader_parameter("sun_dir", sun.normalized())
		mat.set_shader_parameter("wind_direction", wind)
		mat.set_shader_parameter("wind_strength",
			0.44 * float(p.get("grass_field_sway", 0.30)) / 0.30)
		# P9 飓风参数（ToonStyle 单点调参）
		mat.set_shader_parameter("hurricane_on", 1.0 if hurricane_enabled else 0.0)
		mat.set_shader_parameter("hurricane_period", float(p.get("grass_hurricane_period", 54.0)))
		mat.set_shader_parameter("hurricane_peak", float(p.get("grass_hurricane_peak", 0.10)))
		mat.set_shader_parameter("hurricane_strength", float(p.get("grass_hurricane_strength", 2.6)))
		mat.set_shader_parameter("hurricane_wavelength", float(p.get("grass_hurricane_wavelength", 42.0)))
		mat.set_shader_parameter("hurricane_speed", float(p.get("grass_hurricane_speed", 26.0)))


func set_active(active: bool) -> void:
	_node_active = active
	set_process(active)
	for node: MultiMeshInstance3D in _nodes:
		node.visible = active
	if _near_node != null:
		_near_node.visible = active
	_gpu_check_visible()


## 某一格「清晰草是否已上传」的比例（GPU 常驻环带 / 近景层 / 整轮 tier0 三处都算）。
## 供诊断工具用，别让「脚下就绪率」的口径只盯着整轮那一套。
func ready_ratio(cell: Vector2i) -> float:
	if _gpu_on:
		if not _gpu_ready or _gpu_grid_rect.size.x <= 0.0:
			return -1.0
		if _gpu_ring_origin != _gpu_cam_cell or _gpu_ring_origin.x == 99999:
			return -1.0
		if absi(cell.x - _gpu_cam_cell.x) > GPU_RING_RADIUS \
				or absi(cell.y - _gpu_cam_cell.y) > GPU_RING_RADIUS:
			return -1.0
		if not _gpu_grid_covers(cell):
			return -1.0
		# 密度 n0 已由后台精确算出才算就绪（过渡填充值不算）。
		_gpu_dense_mutex.lock()
		var have: bool = _gpu_dense_cells.has(cell)
		_gpu_dense_mutex.unlock()
		return 1.0 if have else -1.0
	if _near_slots.has(cell):
		# 整块提交：打包线程产出后主线程同一帧 _near_flush 就推上去；
		# 没有「入队没搬」的逐株中间态。
		return 1.0
	if _cell_slots.has(cell):
		return 1.0
	return -1.0


## 近景层当前的实例数。
func near_instance_count() -> int:
	if _gpu_on:
		return _gpu_ring_instances
	var n: int = 0
	for v: Variant in _near_slots.values():
		n += (v as PackedFloat32Array).size() / FLOATS_PER
	return n


func stats() -> Dictionary:
	var gpu_n: int = _gpu_ring_instances
	return {
		# total 要把近景层算进来，否则 HUD / 验收会误报「总株数掉了」
		"total": _total + near_instance_count(),
		"near_instances": near_instance_count(),
		# GPU 档：tiers[0]/packed[0] 报常驻环带在显的株数（与其余三档同口径：已上屏）。
		"tiers": [gpu_n if _gpu_on else _mm[0].visible_instance_count,
			_mm[1].visible_instance_count,
			_mm[2].visible_instance_count, _mm[3].visible_instance_count],
		"busy": _busy,
		# 0 idle / 1 网格+归还 / 2 worker / 3 合并（分帧落位）
		"phase": _phase,
		"merge_frames": _merge_frames,
		"merge_ms": _merge_ms,
		"packed": [gpu_n if _gpu_on else _tier_write[0], _tier_write[1],
			_tier_write[2], _tier_write[3]],
		"build_ms": _last_ms,
		"generation": _gen,
		"cells": _build_cells.size(),
		"frustum_culled": _frustum_culled,
		"frustum_on": frustum_cull and _cull_enabled,
		"decimation": decimation_mode,
		# P9 缓存/并行/耦合统计
		"cache_hits": _cache_hits,
		"cache_misses": _cache_misses,
		"slot_reuse": _slot_reuse,
		"cached_cells": _cell_pack.size(),
		"workers": clampi(worker_count, 1, 16),
		"grid_quant": grid_quant_cells,
		"grid_dirty": _grid_dirty,
		# S0 归因：grid 的四段（总/主线程准备/排队/计算）
		"grid_ms": _grid_ms,
		"grid_pre_ms": _grid_pre_ms,
		"grid_queue_ms": _grid_queue_ms,
		"grid_cpu_ms": _grid_cpu_ms,
		"hg_cpu_ms": _hg_cpu_ms,
		"dg_cpu_ms": _dg_cpu_ms,
		"hg_new_pts": _hg_new_pts,
		"hg_reuse_pts": _hg_reuse_pts,
		"dg_new_pts": _dg_new_pts,
		"dg_reuse_pts": _dg_reuse_pts,
		"hg_fallback": _hg_fallback,
		"height_coupling": height_coupling,
	# 整块提交：每档容量 / 是否待提交 / 上一帧提交耗时
	"tier_cap": [_tier_cap[0], _tier_cap[1], _tier_cap[2], _tier_cap[3]],
	"dirty": [int(_tier_dirty[0]), int(_tier_dirty[1]),
		int(_tier_dirty[2]), int(_tier_dirty[3])],
	"flush_ms": float(_flush_us) / 1000.0,
	# 近景层
	"near_cells": GPU_RING_CELLS if _gpu_on else _near_cells.size(),
	"near_slots_cells": _near_slots.size(),
	"near_write": gpu_n if _gpu_on else _near_write,
	"near_cap": GPU_RING_POOL if _gpu_on else _near_cap,
	"near_visible": gpu_n if _gpu_on else (_near_mm.visible_instance_count if _near_mm != null else 0),
	"near_built": _near_built,
	"near_ms": _near_ms,
	"near_urgent": _near_waiting.size(),
	"near_fail": _near_fail,
	"near_center": _near_center,
	# P10 GPU 常驻环带诊断
	"gpu_tier0": _gpu_on,
	"gpu_ready": _gpu_ready,
	"gpu_ring_inst": _gpu_ring_instances,
	"gpu_ring_missing": _gpu_ring_missing,
	"gpu_cam_cell": _gpu_cam_cell,
	"gpu_pool": GPU_RING_POOL,
}
