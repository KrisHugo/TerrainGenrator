extends Node3D
## 高密度草海：泊松/抖动格撒点 + 运行时高度·密度场 + 四层 LOD + 缓存/并行上传。
##
## 参考（已读源码）：javimosch/opengrass MIT
## - world-snapped tiles、LOD_FRACTIONS 前缀点集避免跳变
## - 密度图红通道 + step(hash,m) 随机剔除、heightmap 红通道双线性取高
## - INSTANCE_CUSTOM 打包逐株相位 / 世界坐标
##
## P9 五项增强：缓存 / 并行 / 远景 LOD / 高度图耦合 / 飓风。
##
## P10（P1）：四档全部改为「显卡常驻环带」。每档一个固定环形格带 + 固定实例池，
## 实例矩阵恒等、启动上传一次；位置/姿态/高度/色调/风相位全部由顶点着色器按
## (世界格, 格内序号) 现算（与 CPU quota 点集/打包逐式一致）。移动只更新很小的
## 环带配额纹理（每格 16 字节）和相机格 uniform，不再重建/重传实例。
## 密度配额 n0 由后台 worker 线程组按相机邻域预取 CoverageField 并缓存。
## 旧的逐格点集槽位表 / 整档缓冲 / 合并上传 / 近景急件通道整套已移除。
##
## P10（P2）：再补一条 300m 远景大贴片带（第 5 个常驻环带，24m 粗格 × 48 席大贴片：
## 7.2m×2.4m、2 片十字单四边形，着色器按 UV 剪 6 株草簇剪影）；78→104m 与 tier3 淡出段
## 同像素 bayer 反相交叉淡入，252→300m 淡出交给地形草皮色带/雾。同时高度/生长网格
## 改为 8m 步距、覆盖 408m 半径（103×103），并把首轮网格排到地形高度环就绪之后再建
## （避免对未就绪的环逐点回退昂贵解析高度，冷启动首轮网格约 0.28s、hg_fallback=0）。

const GrassBladeMesh := preload("res://scripts/GrassBladeMesh.gd")
const ToonStyle := preload("res://scripts/ToonStyle.gd")
const CoverageField := preload("res://scripts/CoverageField.gd")
const PATTERN_PATH := "res://assets/grass_poisson_8m.bin"
const CHUNK_PATH := "res://assets/grass_chunks_8m.bin"
const SHADER_PATH := "res://shaders/grass_wind.gdshader"
const FLOATS_PER: int = 16  # xaxis3 yaxis3 zaxis3 origin3 + phase, tint, wx, wz
const TIER_COUNT: int = 4
## P10 P2：第 5 个常驻环带（_gpu_rings/FAR_INDEX）= 300m 远景大贴片带。
## 粗格 24m（3×8m）一簇 × 最多 48 片大贴片；格数 528、池 25344。
const FAR_INDEX: int = 4
const FAR_CELL_M: float = 24.0
const FAR_SEATS: int = 48
## 远景带在「粗格 metric」下的近界：gap>70m 才收粗格，铺到 tier3 78→104m 渐隐段。
const FAR_GAP_MIN: float = 70.0
## B2/P2：一个量化块（8 cell = 64m）切成 8 个格间距 → 网格步距 = tile_size = 8m，
## 覆盖 300m 远带 + 64m 量化块 + 24m 粗格余量后为 103×103（步距整数倍，跨块重叠区逐点对齐）。
const GRID_LATTICE_PER_QUANT: int = 8
## 阶段 3：解析配额。40×40 均匀网格作位置骨架，第 k 株只由 (cell, k) 决定，
## tier 不进入位置 hash；四档共用同一序列，按 stride 1/2/10/30 取子集。
const QUOTA_GRID: int = 40
const MAX_PER_CELL: int = 1600
const QUOTA_STEPS: Array[int] = [1, 2, 10, 30]
const QUOTA_PERM_COUNT: int = 4
## P10 P1：密度缓存比最外环多预取 1 圈，移动一格时外环新格已提前算好。
const GPU_DENSE_PREFETCH: int = 1

@export var density_map: Texture2D
@export var height_map: Texture2D
@export var terrain_rect: Rect2 = Rect2(-128.0, -128.0, 256.0, 256.0)
@export var tile_size: float = 8.0
@export var radius: float = 104.0
## P2：远景大贴片带外缘（米）。设为 0 可关闭远带（只保留 0~104m 四档）。
@export var far_radius: float = 300.0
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

# 剔除（保留参数与统计口径；GPU 环带固定覆盖整圈，不做逐格视锥剔除）
@export var frustum_cull: bool = true
@export var frustum_padding: float = 1.35
@export var cull_rotation_deg: float = 14.0
@export var cull_sides: bool = false
@export var decimation_mode: int = 0

@export_range(0.05, 1.0, 0.05) var preview_density: float = 1.0
@export var use_l1_blade: bool = true
## 阶段 3 A/B：true=CoverageField 解析配额；false=旧的逐点密度拒绝（保留作 CPU 对照）。
@export var quota_mode: bool = true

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
var _mats: Array[ShaderMaterial] = []
var _caps: Array[int] = []
var _dimg: Image
var _himg: Image
var _center: Vector2i = Vector2i(99999, 99999)

# ---- CPU 对照参考（测试/验收用；渲染不再走这里）----
# cell -> [PackedFloat32Array x TIER_COUNT]（quota 点集，按 LOD stride 子集）
var _cache: Dictionary = {}
var _cache_sig: String = ""
var _quota_perms: Array = []

# ---- P10 P1：四档显卡常驻环带 ----------------------------------------------
var _gpu_on: bool = true                  # 兼容旧工具字段（现恒为常驻环带）
var _node_active: bool = true
var _gpu_ready: bool = false
var _gpu_grid_tex: ImageTexture = null
var _gpu_perm_tex: ImageTexture = null
## 每档：{tier,cells,cellset,stride,seats,pool,mm,node,mat,tex,origin,cam_key,cell_m,instances,missing,dirty}
## 前 4 项是近景四档（8m 格），第 5 项（FAR_INDEX）是 300m 远景带（24m 粗格）。
var _gpu_rings: Array = []
var _gpu_mm: MultiMesh = null             # tier0 实例池（兼容旧字段）
var _gpu_mat: ShaderMaterial = null       # tier0 材质（兼容旧字段）
## 高度/法线/生长纹理的原始浮点（n×n×4）由网格线程填、主线程取回后上传。
var _gpu_grid_payload: PackedFloat32Array = PackedFloat32Array()
var _gpu_grid_payload_n: int = 0
var _gpu_grid_payload_rect: Rect2 = Rect2()
var _gpu_grid_rect: Rect2 = Rect2()
var _gpu_grid_tex_n: int = 0
var _gpu_cam_cell: Vector2i = Vector2i(99999, 99999)
var _gpu_ring_instances: int = 0
var _gpu_ring_missing: int = 0
var _near_write: int = 0                  # tier0 环带当前株数（兼容统计字段）
## 密度缓存：世界 cell -> n0（后台 worker 组按相机邻域预取 CoverageField）。
var _dens_cache: Dictionary = {}
var _dens_needed: Dictionary = {}
var _dens_job_cells: Array[Vector2i] = []
var _dens_job_seed: int = 0
var _dens_job_n: int = 1
var _dens_out: Array = []
var _dens_group_id: int = -1
var _dens_wseed: int = -1
var _gpu_dense_max_r: int = 1

# 高度/密度/生长格
var _hg_n: int = 97
var _hg_cur_n: int = 97
var _hg_data: PackedFloat32Array = PackedFloat32Array()
var _rd_n: int = 65
var _rd_data: PackedFloat32Array = PackedFloat32Array()   # 密度
var _rg_data: PackedFloat32Array = PackedFloat32Array()   # P9 生长因子

# 网格重建状态机（跨 64m 量化块 / 换 seed 时重建高度·生长格）
var _build_cells: Array[Vector2i] = []
var _grid_id: int = -1
var _phase: int = 0   # 0 idle / 1 网格线程在飞
var _gen: int = 0
var _total: int = 0
var _busy: bool = false
var _last_ms: int = 0
var _build_start_ms: int = 0
var _grid_ms: int = 0
# S0 归因：grid 的墙钟拆成 池排队(queue) + 真正计算(cpu)。
var _grid_pre_ms: int = 0
var _grid_pre_split: String = ""
var _grid_queue_ms: int = 0
var _grid_cpu_ms: int = 0
var _grid_submit_us: int = 0
var _hg_cpu_ms: int = 0
var _dg_cpu_ms: int = 0
var _hg_new_pts: int = 0
var _hg_reuse_pts: int = 0
var _dg_new_pts: int = 0
var _dg_reuse_pts: int = 0
var _hg_fallback: int = 0
var _grid_rings: String = ""
var _grid_world_ctr: Vector2 = Vector2.ZERO
var _build_focus: Vector3 = Vector3.ZERO
var _last_cull_fwd: Vector3 = Vector3.FORWARD
var _frustum_culled: int = 0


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
	# P10 P2：网格要覆盖 300m 远带（粗格 24m）+ 8 格量化块最大偏移（64m）+ 边距。
	# 步距改为 8m（GRID_LATTICE_PER_QUANT=8）：pad=408m、103×103（约 0.19s 首建）。
	# pad 仍是格步长整数倍，所以重叠区格点世界坐标与旧格完全一致（可逐点复用）。
	var step: float = tile_size * float(grid_quant_cells) / float(GRID_LATTICE_PER_QUANT)
	var reach: float = radius
	if far_radius > 0.0:
		reach = maxf(reach, far_radius + FAR_CELL_M)
	var pad_raw: float = reach + float(grid_quant_cells) * tile_size + tile_size * 2.0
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
	if runtime_mode:
		_reprepare_runtime()
	else:
		_load_chunk_index()
		if density_map != null:
			_dimg = density_map.get_image()
		if height_map != null:
			_himg = height_map.get_image()
	_caps = [max_tier0, max_tier1, max_tier2, max_tier3]
	_gpu_init()
	print("GRASS scatter ready chunks=", _chunk_offsets.size(), " tiers=", TIER_COUNT,
			" gpu_rings=", _gpu_rings.size())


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
## P2：第 5 档（300m 远带）用更省的大贴片：2 片十字交叉 × 单四边形（4 顶点/片）。
func _tier_mesh(t: int) -> ArrayMesh:
	if t == FAR_INDEX:
		return _far_patch_mesh()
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


## P2：300m 远景大贴片（4 顶点/片）：2 片十字交叉单四边形，7.2m 宽 × 2.4m 高。
## 轮廓由着色器 lod_tier==4 分支按 UV 剪出 6 株草簇剪影（尖顶 + 高低错落），不是实心矩形。
## UV.y 仍是根 0 → 尖 1；法线数组供着色器混合地形法线 + 程序法线贴图。
func _far_patch_mesh() -> ArrayMesh:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var cols := PackedColorArray()
	var idx := PackedInt32Array()
	var planes: int = 2
	var half_width: float = 3.6
	var blade_height: float = 2.4
	for b in range(planes):
		var a: float = float(b) * TAU / float(planes)
		var nx: float = cos(a)
		var nz: float = sin(a)
		var right: Vector3 = Vector3(nx, 0.0, nz) * half_width
		var nn: Vector3 = Vector3(nx * 0.35, 1.0, nz * 0.35).normalized()
		var base: int = verts.size()
		verts.append(-right)
		verts.append(right)
		verts.append(-right + Vector3.UP * blade_height)
		verts.append(right + Vector3.UP * blade_height)
		uvs.append_array([Vector2(0.0, 0.0), Vector2(1.0, 0.0),
				Vector2(0.0, 1.0), Vector2(1.0, 1.0)])
		cols.append_array([Color(0.0, 0.0, 0.0, 1.0), Color(0.0, 1.0, 0.0, 1.0),
				Color(1.0, 0.0, 0.0, 1.0), Color(1.0, 1.0, 0.0, 1.0)])
		norms.append_array([nn, nn, nn, nn])
		idx.append_array([base, base + 1, base + 2, base + 1, base + 3, base + 2])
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
	_grid_prev_rect = Rect2()
	_grid_prev_n = 0
	_grid_safe_rect = Rect2()
	_hg_prev = PackedFloat32Array()
	_rd_prev = PackedFloat32Array()
	_rg_prev = PackedFloat32Array()
	# 密度缓存与环带作废：下一次 _gpu_step 会按新 seed 重新预取。
	_dens_cache.clear()
	_dens_needed.clear()
	_dens_wseed = -1
	_dens_job_cells = []
	if _dens_group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(_dens_group_id)
		_dens_group_id = -1
	_dens_out = []
	_gpu_cam_cell = Vector2i(99999, 99999)
	for ring: Dictionary in _gpu_rings:
		ring["origin"] = Vector2i(99999, 99999)
		ring["cam_key"] = Vector2i(99999, 99999)
		ring["dirty"] = true
		ring["instances"] = 0
		ring["missing"] = 0
	_gpu_ring_instances = 0
	_gpu_ring_missing = 0
	_total = 0
	_near_write = 0
	_gpu_ready = false
	_gpu_check_visible()
	_grid_dirty = true


## gap 定义：切比雪夫距离 -1 格，再乘格距（与旧 _tier_for 完全一致）。
func _tier_for_rel(dx: int, dz: int) -> int:
	var gap: float = Vector2(
		float(maxi(absi(dx) - 1, 0)),
		float(maxi(absi(dz) - 1, 0))).length() * tile_size
	if gap <= lod_near:
		return 0
	if gap <= lod_mid:
		return 1
	if gap <= lod_far:
		return 2
	if gap <= radius:
		return 3
	return -1


func _tier_for(cell: Vector2i) -> int:
	return _tier_for_rel(cell.x - _center.x, cell.y - _center.y)


## 四档近景环带 + 第 5 条 300m 远景大贴片带（粗格 24m）。每档席位上限：
## 近景 tier0 1600 / tier1 800 / tier2 160 / tier3 54（按 stride 1/2/10/30）；
## 远景带 48 席大贴片（stride=1，n0 由该粗格中心 8m CoverageField 采样换算 0..FAR_SEATS）。
## 世界位置只由 (格, 序号) 决定，所以环带随相机平移不需要重写实例缓冲。
func _build_ring_defs() -> Array:
	var defs: Array = [[], [], [], []]
	var span: int = ceili(radius / tile_size)
	for dz in range(-span, span + 1):
		for dx in range(-span, span + 1):
			if sqrt(float(dx * dx + dz * dz)) * tile_size > radius + tile_size:
				continue
			var t: int = _tier_for_rel(dx, dz)
			if t >= 0:
				(defs[t] as Array).append(Vector2i(dx, dz))
	var out: Array = []
	for t in range(TIER_COUNT):
		var stride: int = QUOTA_STEPS[t]
		var seats: int = (MAX_PER_CELL + stride - 1) / stride
		var cells: Array = defs[t]
		var cellset: Dictionary = {}
		for o: Vector2i in cells:
			cellset[o] = true
		out.append({
			"tier": t,
			"cells": cells,
			"cellset": cellset,
			"stride": stride,
			"seats": seats,
			"pool": cells.size() * seats,
			"cell_m": tile_size,
		})
	if far_radius > 0.0:
		var far_cells: Array = []
		var fspan: int = ceili((far_radius + FAR_CELL_M) / FAR_CELL_M) + 1
		for dz in range(-fspan, fspan + 1):
			for dx in range(-fspan, fspan + 1):
				var gap: float = Vector2(
					float(maxi(absi(dx) - 1, 0)),
					float(maxi(absi(dz) - 1, 0))).length() * FAR_CELL_M
				if gap <= FAR_GAP_MIN or gap > far_radius:
					continue
				if sqrt(float(dx * dx + dz * dz)) * FAR_CELL_M > far_radius + FAR_CELL_M:
					continue
				far_cells.append(Vector2i(dx, dz))
		var fset: Dictionary = {}
		for o: Vector2i in far_cells:
			fset[o] = true
		out.append({
			"tier": FAR_INDEX,
			"cells": far_cells,
			"cellset": fset,
			"stride": 1,
			"seats": FAR_SEATS,
			"pool": far_cells.size() * FAR_SEATS,
			"cell_m": FAR_CELL_M,
		})
	return out


func _gpu_init() -> void:
	var shader: Shader = load(SHADER_PATH) as Shader
	var normal_tex: ImageTexture = _make_normal_map()
	_gpu_perm_tex = _gpu_make_perm_tex()
	var defs: Array = _build_ring_defs()
	_gpu_rings.clear()
	_mats.clear()
	var max_r: int = 0
	for t in range(defs.size()):
		var d: Dictionary = defs[t]
		var cells: Array = d["cells"]
		var seats: int = int(d["seats"])
		var pool: int = int(d["pool"])
		var cell_m: float = float(d.get("cell_m", tile_size))
		var is_far: bool = t == FAR_INDEX
		if not is_far:
			for o: Vector2i in cells:
				max_r = maxi(max_r, maxi(absi(o.x), absi(o.y)))
		var mat := ShaderMaterial.new()
		mat.shader = shader
		mat.set_shader_parameter("lod_tier", t)
		mat.set_shader_parameter("near_dist", lod_near)
		mat.set_shader_parameter("mid_dist", lod_mid)
		mat.set_shader_parameter("far_dist", lod_far)
		mat.set_shader_parameter("field_radius", radius)
		# 与 tier3 淡出区（lod_far→radius）正好交叉：同像素 bayer 反相，衔接不露缝。
		mat.set_shader_parameter("far_band_in", lod_far)
		mat.set_shader_parameter("far_band_in_full", radius)
		mat.set_shader_parameter("far_band_out_start", maxf(far_radius - 48.0, 0.0))
		mat.set_shader_parameter("far_band_out", maxf(far_radius, radius))
		mat.set_shader_parameter("field_origin", terrain_rect.position)
		mat.set_shader_parameter("wind_direction", wind_direction)
		mat.set_shader_parameter("wind_strength", wind_strength)
		mat.set_shader_parameter("gust_wavelength", gust_wavelength)
		mat.set_shader_parameter("gust_speed", gust_speed)
		mat.set_shader_parameter("jitter_speed", jitter_speed)
		mat.set_shader_parameter("wind_enabled", 1.0 if wind_enabled else 0.0)
		mat.set_shader_parameter("sun_dir", sun_dir.normalized())
		mat.set_shader_parameter("patch_normal_tex", normal_tex)
		# P10：顶点着色器按 INSTANCE_ID 解析环带格 + 格内序号，完全不走实例矩阵。
		# P2：gpu_tile 按档给（近景 8m 格 / 远带 24m 粗格），其余公式同一套。
		mat.set_shader_parameter("gpu_mode", 1.0)
		mat.set_shader_parameter("gpu_seed", seed)
		mat.set_shader_parameter("gpu_tile", cell_m)
		mat.set_shader_parameter("gpu_cam_cell", Vector2(99999.0, 99999.0))
		mat.set_shader_parameter("gpu_perm_tex", _gpu_perm_tex)
		mat.set_shader_parameter("gpu_stride", int(d["stride"]))
		mat.set_shader_parameter("gpu_seats", seats)
		mat.set_shader_parameter("gpu_ring_cells", cells.size())
		_mats.append(mat)
		# 固定实例池：全部恒等矩阵（零旋转/零平移），启动上传一次、之后不再写。
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_custom_data = true
		mm.mesh = _tier_mesh(t)
		mm.instance_count = pool
		var buf := PackedFloat32Array()
		buf.resize(pool * FLOATS_PER)
		for i in range(pool):
			var o: int = i * FLOATS_PER
			buf[o] = 1.0
			buf[o + 5] = 1.0
			buf[o + 10] = 1.0
		mm.buffer = buf
		mm.visible_instance_count = pool
		var mi := MultiMeshInstance3D.new()
		mi.name = ["Tier0_GPU", "Tier1_GPU", "Tier2_GPU", "Tier3_FarNormalPatch", "FarPatchBand_GPU"][t]
		mi.multimesh = mm
		mi.material_override = mat
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		# 所有实例矩阵都在原点，AABB 给大包住整片草海，避免被整块视锥剔除。
		mi.custom_aabb = AABB(Vector3(-1.0e6, -1.0e5, -1.0e6), Vector3(2.0e6, 2.0e5, 2.0e6))
		mi.visible = false
		add_child(mi)
		_gpu_rings.append({
			"tier": t,
			"cells": cells,
			"cellset": d["cellset"],
			"stride": int(d["stride"]),
			"seats": seats,
			"pool": pool,
			"cell_m": cell_m,
			"mm": mm,
			"node": mi,
			"mat": mat,
			"tex": null,
			"data": PackedFloat32Array(),   # 与 gpu_ring_tex 同内容的 CPU 备份（N×4：dx,dz,n0,1）
			"origin": Vector2i(99999, 99999),
			"cam_key": Vector2i(99999, 99999),
			"instances": 0,
			"missing": 0,
			"dirty": true,
		})
	_gpu_mm = _gpu_rings[0]["mm"]
	_gpu_mat = _gpu_rings[0]["mat"]
	_gpu_dense_max_r = max_r + GPU_DENSE_PREFETCH
	_gpu_ready = false
	_gpu_cam_cell = Vector2i(99999, 99999)
	_gpu_ring_instances = 0
	_gpu_ring_missing = 0
	_dens_cache.clear()
	_dens_needed.clear()
	_dens_wseed = -1
	_dens_group_id = -1
	_total = 0
	_near_write = 0


## 近景四档株数（不含 300m 远带）——保持旧 stats["tiers"] 口径不变。
func _gpu_tier_counts() -> Array:
	var out: Array = []
	for t in range(mini(TIER_COUNT, _gpu_rings.size())):
		out.append(int((_gpu_rings[t] as Dictionary)["instances"]))
	return out


## 全部环带（四档 + 300m 远景大贴片带）株数。
func _gpu_ring_counts() -> Array:
	var out: Array = []
	for ring: Dictionary in _gpu_rings:
		out.append(int(ring["instances"]))
	return out


## 远景带：粗格 24m（3×8m 格）。
func _far_step() -> int:
	return maxi(int(roundi(FAR_CELL_M / tile_size)), 1)


## 相机所在的 8m 格 -> 所在远景粗格索引。
func _far_cell_of_cam(c: Vector2i) -> Vector2i:
	var st: int = _far_step()
	return Vector2i(floori(float(c.x) / float(st)), floori(float(c.y) / float(st)))


## 远景粗格 (fg) 的中心 8m 格 -> 该粗格密度缓存键。
func _far_density_key(fg: Vector2i) -> Vector2i:
	var st: int = _far_step()
	return fg * st + Vector2i(st / 2, st / 2)


## 8m 格配额 n0(0..1600) -> 远景粗格大贴片配额（0..FAR_SEATS）。
func _far_n0_from_n8(n8: int) -> int:
	return clampi(roundi(float(n8) * float(FAR_SEATS) / float(MAX_PER_CELL)), 0, FAR_SEATS)


func _gpu_tier_pools() -> Array:
	var out: Array = []
	for ring: Dictionary in _gpu_rings:
		out.append(int(ring["pool"]))
	return out


func _gpu_tier_cell_counts() -> Array:
	var out: Array = []
	for ring: Dictionary in _gpu_rings:
		out.append((ring["cells"] as Array).size())
	return out


func _gpu_total_pool() -> int:
	var s: int = 0
	for ring: Dictionary in _gpu_rings:
		s += int(ring["pool"])
	return s


func _gpu_ring_cells_total() -> int:
	var s: int = 0
	for ring: Dictionary in _gpu_rings:
		s += (ring["cells"] as Array).size()
	return s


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


# ---- 密度配额后台预取（WorkerThreadPool 组任务，主线程独占缓存）--------------
func _dens_refresh(c: Vector2i) -> void:
	_dens_needed.clear()
	var r: int = _gpu_dense_max_r
	for dz in range(-r, r + 1):
		for dx in range(-r, r + 1):
			_dens_needed[c + Vector2i(dx, dz)] = true
	# P2：300m 远带按粗格中心 8m 格预取（多留一圈粗格余量，跨粗格时新格已算好）。
	if far_radius > 0.0:
		var st: int = _far_step()
		var fc: Vector2i = _far_cell_of_cam(c)
		var span: int = ceili((far_radius + FAR_CELL_M * 2.01) / FAR_CELL_M) + 1
		for dz in range(-span, span + 1):
			for dx in range(-span, span + 1):
				var gap: float = Vector2(
					float(maxi(absi(dx) - 1, 0)),
					float(maxi(absi(dz) - 1, 0))).length() * FAR_CELL_M
				if gap <= FAR_GAP_MIN - FAR_CELL_M or gap > far_radius + FAR_CELL_M:
					continue
				if sqrt(float(dx * dx + dz * dz)) * FAR_CELL_M > far_radius + FAR_CELL_M * 2.0:
					continue
				_dens_needed[_far_density_key(fc + Vector2i(dx, dz))] = true
	# 只保留相机邻域 / 远带邻域附近的缓存，字典大小保持固定量级（约 1.5k 格）。
	var keep_r: int = r + 3
	var st: int = _far_step()
	var half_st: int = st / 2
	var fc_now: Vector2i = _far_cell_of_cam(c)
	for k: Vector2i in _dens_cache.keys():
		var keep: bool = absi(k.x - c.x) <= keep_r and absi(k.y - c.y) <= keep_r
		if not keep and far_radius > 0.0 and posmod(k.x - half_st, st) == 0 \
				and posmod(k.y - half_st, st) == 0:
			var fg := Vector2i(floori(float(k.x - half_st) / float(st)),
					floori(float(k.y - half_st) / float(st)))
			var rel: Vector2i = fg - fc_now
			var gapk: float = Vector2(
				float(maxi(absi(rel.x) - 1, 0)),
				float(maxi(absi(rel.y) - 1, 0))).length() * FAR_CELL_M
			if gapk > FAR_GAP_MIN - FAR_CELL_M * 2.0 and gapk <= far_radius + FAR_CELL_M * 2.0:
				keep = true
		if not keep:
			_dens_cache.erase(k)


func _dens_dispatch(wseed: int) -> void:
	if _dens_group_id >= 0 or _dens_needed.is_empty():
		return
	var missing: Array[Vector2i] = []
	for cell: Vector2i in _dens_needed.keys():
		if not _dens_cache.has(cell):
			missing.append(cell)
	if missing.is_empty():
		return
	_dens_job_cells = missing
	_dens_job_seed = wseed
	var n: int = clampi(worker_count, 1, 8)
	_dens_job_n = n
	_dens_out = []
	for i in range(n):
		_dens_out.append([])
	_dens_group_id = WorkerThreadPool.add_group_task(Callable(self, "_dens_worker"), n)


## worker：每个线程写自己的独立结果数组，互不共享容器（纯函数 CoverageField）。
func _dens_worker(wi: int) -> void:
	var out: Array = _dens_out[wi]
	var n: int = _dens_job_n
	var wseed: int = _dens_job_seed
	var jobs: Array[Vector2i] = _dens_job_cells
	var i: int = wi
	while i < jobs.size():
		var cell: Vector2i = jobs[i]
		out.append([cell, _gpu_dense_compute(cell, wseed)])
		i += n


## 主线程收回密度结果；有变化就把四张环带配额表标脏（每张表 ≤ 236 格，重建极便宜）。
func _dens_poll(wseed: int) -> bool:
	if _dens_group_id < 0:
		return false
	if not WorkerThreadPool.is_group_task_completed(_dens_group_id):
		return false
	WorkerThreadPool.wait_for_group_task_completion(_dens_group_id)
	var job_seed: int = _dens_job_seed
	var got: int = 0
	if job_seed == wseed:
		for out: Array in _dens_out:
			for rec: Array in out:
				var cell: Vector2i = rec[0]
				var n0: int = int(rec[1])
				if int(_dens_cache.get(cell, -1)) != n0:
					_dens_cache[cell] = n0
					got += 1
		if got > 0:
			for ring: Dictionary in _gpu_rings:
				ring["dirty"] = true
	_dens_group_id = -1
	_dens_job_cells = []
	_dens_out = []
	return true


func _dens_pending_count() -> int:
	var miss: int = 0
	for cell: Vector2i in _dens_needed.keys():
		if not _dens_cache.has(cell):
			miss += 1
	return miss


## 主线程每帧：相机跨格/换 seed 刷新密度需求与环带配额纹理（每格 16 字节）。
func _gpu_step(c: Vector2i, _focus: Vector3) -> void:
	var wseed: int = seed
	if world != null and is_instance_valid(world):
		wseed = int(world.seed)
	var cam_changed: bool = c != _gpu_cam_cell or wseed != _dens_wseed
	if cam_changed:
		if wseed != _dens_wseed:
			_dens_cache.clear()
			_dens_wseed = wseed
		_gpu_cam_cell = c
		_dens_refresh(c)
		_build_cells.clear()
		var fc: Vector2i = _far_cell_of_cam(c)
		for t in range(_gpu_rings.size()):
			var ring: Dictionary = _gpu_rings[t]
			var cam_key: Vector2i = fc if t == FAR_INDEX else c
			for o: Vector2i in (ring["cells"] as Array):
				_build_cells.append(_far_density_key(cam_key + o) if t == FAR_INDEX else cam_key + o)
			ring["dirty"] = true
	var finished: bool = _dens_poll(wseed)
	if cam_changed or finished:
		_dens_dispatch(wseed)
	for t in range(_gpu_rings.size()):
		var ring: Dictionary = _gpu_rings[t]
		if bool(ring["dirty"]) or (ring["origin"] as Vector2i) != c:
			_gpu_build_ring(t, c)
	_gpu_check_visible()


## 重建某档环带配额表（N×1 RGBAF：r=dx, g=dz, b=n0, a=1）并推给该档材质。
## 近景 n0=0..1600；远带 n0=0..FAR_SEATS（由粗格中心 8m 格密度换算）。
## 还没算到的格用本档已知格均值过渡（极端全未知时按满额显示，很快被精确值替换）。
func _gpu_build_ring(t: int, c: Vector2i) -> void:
	var ring: Dictionary = _gpu_rings[t]
	var cells: Array = ring["cells"]
	var stride: int = int(ring["stride"])
	var is_far: bool = t == FAR_INDEX
	var cam_key: Vector2i = _far_cell_of_cam(c) if is_far else c
	var arr := PackedFloat32Array()
	arr.resize(cells.size() * 4)
	var n0s := PackedInt32Array()
	n0s.resize(cells.size())
	var sum_known: int = 0
	var cnt_known: int = 0
	var missing: int = 0
	for i in range(cells.size()):
		var o: Vector2i = cells[i]
		var key: Vector2i = _far_density_key(cam_key + o) if is_far else (c + o)
		if _dens_cache.has(key):
			var n8: int = int(_dens_cache[key])
			var v: int = _far_n0_from_n8(n8) if is_far else n8
			n0s[i] = v
			sum_known += v
			cnt_known += 1
		else:
			n0s[i] = -1
			missing += 1
	var fill: int = FAR_SEATS if is_far else MAX_PER_CELL
	if cnt_known > 0:
		fill = roundi(float(sum_known) / float(cnt_known))
	var inst_sum: int = 0
	for i in range(cells.size()):
		var o: Vector2i = cells[i]
		var n0: int = n0s[i]
		if n0 < 0:
			n0 = fill
		arr[i * 4] = float(o.x)
		arr[i * 4 + 1] = float(o.y)
		arr[i * 4 + 2] = float(n0)
		arr[i * 4 + 3] = 1.0
		inst_sum += (n0 + stride - 1) / stride
	var img: Image = Image.create_from_data(cells.size(), 1, false,
			Image.FORMAT_RGBAF, arr.to_byte_array())
	var tex: ImageTexture = ring["tex"]
	var mat: ShaderMaterial = ring["mat"]
	if tex == null:
		tex = ImageTexture.create_from_image(img)
		ring["tex"] = tex
		mat.set_shader_parameter("gpu_ring_tex", tex)
	else:
		tex.update(img)
	mat.set_shader_parameter("gpu_cam_cell", Vector2(float(cam_key.x), float(cam_key.y)))
	ring["data"] = arr
	ring["origin"] = c
	ring["cam_key"] = cam_key
	ring["instances"] = inst_sum
	ring["missing"] = missing
	ring["dirty"] = false
	var total: int = 0
	var missing_total: int = 0
	for r: Dictionary in _gpu_rings:
		total += int(r["instances"])
		missing_total += int(r["missing"])
	_gpu_ring_instances = total
	_gpu_ring_missing = missing_total
	_total = total
	_near_write = int((_gpu_rings[0] as Dictionary)["instances"])


## 网格线程（WorkerThreadPool）内调用：把 n×n 高度/法线/生长格拼成 RGBAF 平铺浮点。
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
	var n: int = _gpu_grid_payload_n
	if n < 2 or _gpu_grid_payload.size() != n * n * 4:
		return
	var img: Image = Image.create_from_data(n, n, false, Image.FORMAT_RGBAF,
			_gpu_grid_payload.to_byte_array())
	if _gpu_grid_tex == null:
		_gpu_grid_tex = ImageTexture.create_from_image(img)
		for mat: ShaderMaterial in _mats:
			mat.set_shader_parameter("gpu_grid_tex", _gpu_grid_tex)
	else:
		_gpu_grid_tex.update(img)
	var rect: Rect2 = _gpu_grid_payload_rect
	var size_x: float = maxf(rect.size.x, 0.001)
	var size_y: float = maxf(rect.size.y, 0.001)
	for mat: ShaderMaterial in _mats:
		mat.set_shader_parameter("gpu_grid_origin", rect.position)
		mat.set_shader_parameter("gpu_grid_inv",
				Vector2(float(n - 1) / size_x, float(n - 1) / size_y))
		mat.set_shader_parameter("gpu_grid_n", float(n))
	_gpu_grid_rect = rect
	_gpu_grid_tex_n = n
	_gpu_ready = true
	_gpu_check_visible()


func _gpu_grid_covers(cell: Vector2i) -> bool:
	if _gpu_grid_rect.size.x <= 0.0 or _gpu_grid_tex_n < 2:
		return false
	# pad 已按「量化块最大偏移 + 环带斜角」留够（见 _reprepare_runtime），
	# 这里只留 1 格余量，确保整格采样点都在纹理矩形内。
	var p := Vector2((float(cell.x) + 0.5) * tile_size, (float(cell.y) + 0.5) * tile_size)
	return _gpu_grid_rect.grow(-tile_size).has_point(p)


func _gpu_check_visible() -> void:
	for ring: Dictionary in _gpu_rings:
		var node: MultiMeshInstance3D = ring["node"]
		if node != null:
			node.visible = _node_active and _gpu_ready \
					and (ring["origin"] as Vector2i).x != 99999


# ---- 高度/生长网格重建（仅跨 64m 量化块 / 换 seed/preset 触发）----------------
func _grid_thread() -> void:
	var enter_us: int = Time.get_ticks_usec()
	_grid_queue_ms = maxi((enter_us - _grid_submit_us) / 1000, 0)
	if runtime_mode:
		var h0: int = Time.get_ticks_usec()
		_build_height_grid()
		_hg_cpu_ms = (Time.get_ticks_usec() - h0) / 1000
		var d0: int = Time.get_ticks_usec()
		_build_density_grid()
		_dg_cpu_ms = (Time.get_ticks_usec() - d0) / 1000
		_hg_prev = PackedFloat32Array()
		_rd_prev = PackedFloat32Array()
		_rg_prev = PackedFloat32Array()
		_grid_cpu_ms = (Time.get_ticks_usec() - enter_us) / 1000
	_gpu_pack_grid_payload()


func _launch_grid_build(focus: Vector3) -> void:
	_build_focus = focus
	_build_start_ms = Time.get_ticks_msec()
	_gen += 1
	_busy = true
	_phase = 1
	_grid_pre_ms = 0
	_grid_submit_us = Time.get_ticks_usec()
	_grid_id = WorkerThreadPool.add_task(Callable(self, "_grid_thread"), true, "grass_grid")


func _join_grid_task(upload: bool) -> void:
	if _grid_id >= 0:
		WorkerThreadPool.wait_for_task_completion(_grid_id)
		_grid_id = -1
		_grid_ms = maxi(Time.get_ticks_msec() - _build_start_ms, 0)
		if upload:
			_gpu_upload_grid()
			_grid_dirty = false
	_busy = false
	_phase = 0
	_last_ms = maxi(Time.get_ticks_msec() - _build_start_ms, 0)
	if upload:
		print("GRASS rebuild done cells=", _gpu_ring_cells_total(), " total=", _total,
				" tiers=", str(_gpu_tier_counts()), " ms=", _last_ms,
				" grid=", _grid_ms, " gridq=", _grid_queue_ms, " gridcpu=", _grid_cpu_ms,
				" hg=", _hg_cpu_ms, " dg=", _dg_cpu_ms,
				" hgnew=", _hg_new_pts, " hgreuse=", _hg_reuse_pts,
				" dgnew=", _dg_new_pts, " dgreuse=", _dg_reuse_pts,
				" hgfall=", _hg_fallback, " rings=[", _grid_rings, "]",
				" wctr=", _grid_world_ctr)


## 外部（工具/桥接层）强制重建：跨量化块或换 seed 才真正重建网格。
func _start_rebuild(c: Vector2i, focus: Vector3) -> void:
	if _busy:
		_join_grid_task(false)
	_center = c
	_build_focus = focus
	if runtime_mode:
		_reprepare_runtime()
	if _grid_dirty:
		_launch_grid_build(focus)
	else:
		_gen += 1
		_last_ms = 0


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



## P2 首屏排序：首轮高度/生长网格必须等地形高度环就绪后再建，
## 这样全部采样走 O(1) 的 ring_height_at（约 2µs/点），不再逐点回退解析高度（约 1ms/点）。
func _world_heights_ready() -> bool:
	if not runtime_mode or world == null or not is_instance_valid(world):
		return true
	if world.has_method("grass_heights_ready"):
		return bool(world.call("grass_heights_ready"))
	var dr: Variant = world.get("_depth_rings")
	if dr is Dictionary:
		return (dr as Dictionary).has(0) and (dr as Dictionary).has(1)
	return true


func _process(_delta: float) -> void:
	var pf: bool = profile_sections
	var p0: int = Time.get_ticks_usec() if pf else 0
	var focus: Vector3 = _camera_pos()
	var c: Vector2i = Vector2i(floori(focus.x / tile_size), floori(focus.z / tile_size))
	var sig: String = _cache_signature()
	if sig != _cache_sig:
		if _busy:
			_join_grid_task(false)
		_cache_sig = sig
		_reset_cache()
		_grid_dirty = true
		_center = c
		for ring: Dictionary in _gpu_rings:
			var mat: ShaderMaterial = ring["mat"]
			mat.set_shader_parameter("gpu_seed", seed)
			mat.set_shader_parameter("gpu_tile", float(ring["cell_m"]))
	elif c != _center:
		_center = c
	# 量化块只在网格任务空闲时切换：worker 正读 terrain_rect/_grid_n，主线程不能改。
	if runtime_mode and not _busy:
		_reprepare_runtime()
	var p1: int = Time.get_ticks_usec() if pf else 0
	_gpu_step(c, focus)
	var p2: int = Time.get_ticks_usec() if pf else 0
	if _grid_dirty and not _busy and _world_heights_ready():
		_launch_grid_build(focus)
	if _busy and _grid_id >= 0 and WorkerThreadPool.is_task_completed(_grid_id):
		_join_grid_task(true)
	for mat: ShaderMaterial in _mats:
		mat.set_shader_parameter("cam_pos", focus)
	var p3: int = Time.get_ticks_usec() if pf else 0
	# 分段耗时（µs）：签名/中心更新 / gpu_step / 网格提交 / 保留 / ... / total / phase / busy
	if pf:
		_prof_sections = PackedInt32Array([
			p1 - p0, p2 - p1, p3 - p2, 0, 0, 0, 0,
			p3 - p0, _phase, 1 if _busy else 0])


func _exit_tree() -> void:
	if _grid_id >= 0:
		WorkerThreadPool.wait_for_task_completion(_grid_id)
		_grid_id = -1
	if _dens_group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(_dens_group_id)
		_dens_group_id = -1
	_phase = 0
	_busy = false


func set_active(active: bool) -> void:
	_node_active = active
	set_process(active)
	_gpu_check_visible()


## 某一格当前是否已由 GPU 常驻环带按目标档位就绪：
## 1) 高度网格纹理已传且覆盖该格；2) 该格属于近景四档环带之一（或 300m 远带的粗格）
##    且环带配额表已对齐相机格；3) 该格的精确密度配额已后台算好（均值过渡不算就绪）。
func ready_ratio(cell: Vector2i) -> float:
	if not _gpu_ready or _gpu_cam_cell.x == 99999:
		return -1.0
	if not _gpu_grid_covers(cell):
		return -1.0
	var rel: Vector2i = cell - _gpu_cam_cell
	var tier: int = _tier_for_rel(rel.x, rel.y)
	if tier >= 0:
		var ring: Dictionary = _gpu_rings[tier]
		# 近景环带按圆角裁剪，tier>=0 但不在环带格集合里的边角格不归近景管 → 落到下面远带判定。
		if (ring["cellset"] as Dictionary).has(rel):
			if (ring["origin"] as Vector2i) != _gpu_cam_cell:
				return -1.0
			if not _dens_cache.has(cell):
				return -1.0
			return 1.0
	# P2：近景四档之外 → 看是否落在 300m 远景大贴片带的粗格内。
	if far_radius <= 0.0 or _gpu_rings.size() <= FAR_INDEX:
		return -1.0
	var st: int = _far_step()
	var fg := Vector2i(floori(float(cell.x) / float(st)), floori(float(cell.y) / float(st)))
	var fc: Vector2i = _far_cell_of_cam(_gpu_cam_cell)
	var far_ring: Dictionary = _gpu_rings[FAR_INDEX]
	if not (far_ring["cellset"] as Dictionary).has(fg - fc):
		return -1.0
	if (far_ring["origin"] as Vector2i) != _gpu_cam_cell:
		return -1.0
	if not _dens_cache.has(_far_density_key(fg)):
		return -1.0
	return 1.0


func near_instance_count() -> int:
	if _gpu_rings.is_empty():
		return 0
	return int((_gpu_rings[0] as Dictionary)["instances"])


func stats() -> Dictionary:
	var counts: Array = _gpu_tier_counts()
	var all_counts: Array = _gpu_ring_counts()
	var total: int = 0
	for v: int in all_counts:
		total += v
	var far_active: bool = _gpu_rings.size() > FAR_INDEX
	var far_n: int = int(all_counts[FAR_INDEX]) if far_active else 0
	var far_pool: int = int(_gpu_rings[FAR_INDEX]["pool"]) if far_active else 0
	var far_cells: int = ((_gpu_rings[FAR_INDEX]["cells"] as Array).size()) if far_active else 0
	var far_missing: int = int(_gpu_rings[FAR_INDEX]["missing"]) if far_active else 0
	var far_origin: Vector2i = _gpu_rings[FAR_INDEX]["origin"] if far_active else Vector2i(99999, 99999)
	return {
		"total": total,
		"near_instances": int(counts[0]),
		# GPU 常驻：tiers/packed 保持近景四档口径（远带单列 far_*）。
		"tiers": counts.duplicate(),
		"packed": counts.duplicate(),
		"busy": _busy or _gpu_ring_missing > 0,
		"phase": _phase,
		"merge_frames": 0,
		"merge_ms": 0,
		"build_ms": _last_ms,
		"generation": _gen,
		"cells": _build_cells.size(),
		"frustum_culled": 0,
		"frustum_on": frustum_cull,
		"decimation": decimation_mode,
		"cache_hits": 0,
		"cache_misses": 0,
		"slot_reuse": 0,
		"cached_cells": 0,
		"workers": clampi(worker_count, 1, 8),
		"grid_quant": grid_quant_cells,
		"grid_dirty": _grid_dirty,
		"grid_n": _gpu_grid_tex_n,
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
		"tier_cap": _gpu_tier_pools(),
		"dirty": [0, 0, 0, 0],
		"flush_ms": 0.0,
		"near_cells": int(((_gpu_rings[0] as Dictionary)["cells"] as Array).size()) if not _gpu_rings.is_empty() else 0,
		"near_slots_cells": 0,
		"near_write": int(counts[0]),
		"near_cap": int((_gpu_rings[0] as Dictionary)["pool"]) if not _gpu_rings.is_empty() else 0,
		"near_visible": int(counts[0]),
		"near_built": 0,
		"near_ms": 0.0,
		"near_urgent": 0,
		"near_fail": 0,
		"near_center": _gpu_cam_cell,
		"gpu_tier0": true,
		"gpu_ready": _gpu_ready,
		"gpu_ring_inst": _gpu_ring_instances,
		"gpu_ring_instances": all_counts.duplicate(),
		"gpu_ring_missing": _gpu_ring_missing,
		"gpu_cam_cell": _gpu_cam_cell,
		"gpu_pool": _gpu_total_pool(),
		"gpu_ring_pools": _gpu_tier_pools(),
		"gpu_ring_cells": _gpu_tier_cell_counts(),
		"gpu_dense_cached": _dens_cache.size(),
		"gpu_dense_needed": _dens_needed.size(),
		"gpu_dense_pending": _dens_pending_count(),
		# P2：300m 远景大贴片带
		"far_enabled": far_radius > 0.0,
		"far_radius": far_radius,
		"far_cell_m": FAR_CELL_M,
		"far_instances": far_n,
		"far_pool": far_pool,
		"far_cells": far_cells,
		"far_missing": far_missing,
		"far_origin": far_origin,
	}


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
		# S1 风格化草影：草自身两阶丛影（世界低频斑块，随风缓慢漂移）。
		mat.set_shader_parameter("self_shadow_strength", float(p.get("grass_self_shadow_strength", 0.28)))
		mat.set_shader_parameter("self_shadow_scale", float(p.get("grass_self_shadow_scale", 0.21)))
		mat.set_shader_parameter("self_shadow_sway", float(p.get("grass_self_shadow_sway", 0.42)))


