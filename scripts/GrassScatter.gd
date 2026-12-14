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
@export var upload_budget_us: int = 3500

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
# 每 tier 的可复用槽位栈 / 待上传脏槽位
var _free_slots: Array[PackedInt32Array] = []
var _dirty_slots: Array[PackedInt32Array] = []
var _dirty_i: Array[int] = []
# 每档待上传槽位集合：同一槽位一个周期只入队一次。
# 旧实现 free 与 realloc 各 append 一次，且跨周期不清，队列涨到 200 万级。
var _dirty_set: Array[Dictionary] = []
var _upload_tier: int = 0  # 逐帧轮转起点：一帧只上传一档，避免多块缓冲同时重传
var _tier_pack: Array[PackedFloat32Array] = []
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
var _phase: int = 0   # 0 idle / 1 grid / 2 worker group
var _gen: int = 0
var _total: int = 0
var _busy: bool = false
var _last_ms: int = 0
var _build_start_ms: int = 0
var _grid_ms: int = 0
# S0 归因：grid 的墙钟拆成 主线程准备(pre) + 线程池排队(queue) + 真正计算(cpu) + 检测延迟。
# 只有 cpu 是算法成本；queue 说明被别的任务占住了池子。
var _grid_pre_ms: int = 0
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
		mm.instance_count = _caps[t]
		mm.visible_instance_count = 0
		_mm.append(mm)
		var mi := MultiMeshInstance3D.new()
		mi.name = ["Tier0_Full", "Tier1_Cross3", "Tier2_Card", "Tier3_FarNormalPatch"][t]
		mi.multimesh = mm
		mi.material_override = mat
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)
		_nodes.append(mi)
	# P9：持久槽位缓冲只分配一次（旧实现每次移动都 resize 到满容量，主线程卡顿源之一）
	for t in range(TIER_COUNT):
		_tier_pack.append(PackedFloat32Array())
		_tier_pack[t].resize(_caps[t] * FLOATS_PER)
		_free_slots.append(PackedInt32Array())
		_dirty_slots.append(PackedInt32Array())
		_dirty_i.append(0)
		_dirty_set.append({})
	print("GRASS scatter ready chunks=", _chunk_offsets.size(), " tiers=", TIER_COUNT)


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
	var n: int = _hg_cur_n
	var fx: float = (wx - terrain_rect.position.x) / terrain_rect.size.x * float(n - 1)
	var fz: float = (wz - terrain_rect.position.y) / terrain_rect.size.y * float(n - 1)
	var x0: int = clampi(int(floor(fx)), 0, n - 1)
	var z0: int = clampi(int(floor(fz)), 0, n - 1)
	var x1: int = mini(x0 + 1, n - 1)
	var z1: int = mini(z0 + 1, n - 1)
	var tx: float = clampf(fx - float(x0), 0.0, 1.0)
	var tz: float = clampf(fz - float(z0), 0.0, 1.0)
	var out := Vector3.ZERO
	for k in range(3):
		var a: float = _hg_data[(x0 + z0 * n) * 3 + k]
		var b: float = _hg_data[(x1 + z0 * n) * 3 + k]
		var c: float = _hg_data[(x0 + z1 * n) * 3 + k]
		var d: float = _hg_data[(x1 + z1 * n) * 3 + k]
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
	if data.is_empty():
		return 0.7 if data == _rd_data else 1.0
	var n: int = _rd_n
	var fx: float = (wx - terrain_rect.position.x) / terrain_rect.size.x * float(n - 1)
	var fz: float = (wz - terrain_rect.position.y) / terrain_rect.size.y * float(n - 1)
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
		_dirty_slots[t] = PackedInt32Array()
		_dirty_i[t] = 0
		_dirty_set[t].clear()
		_mm[t].visible_instance_count = 0
	_upload_tier = 0
	# seed/preset 变了：旧格不是同一地形定义，禁止边条复用，整格重建。
	_grid_prev_rect = Rect2()
	_grid_prev_n = 0
	_grid_safe_rect = Rect2()
	_hg_prev = PackedFloat32Array()
	_rd_prev = PackedFloat32Array()
	_rg_prev = PackedFloat32Array()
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
	var t0: int = Time.get_ticks_msec()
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
	var span: int = ceili(radius / tile_size)
	for z in range(-span, span + 1):
		for x in range(-span, span + 1):
			var cell: Vector2i = c + Vector2i(x, z)
			var dx: float = float(x) * tile_size + tile_size * 0.5
			var dz: float = float(z) * tile_size + tile_size * 0.5
			if sqrt(dx * dx + dz * dz) > radius + tile_size:
				continue
			if not _cell_in_frustum(cell):
				_frustum_culled += 1
				continue
			var tier: int = _tier_for(cell)
			if tier < 0:
				continue
			_build_cells.append(cell)
			_desired[cell] = tier
	# 释放不再需要 / 换层的 cell 槽位（只标记脏，不整批清零）
	for cell: Vector2i in _cell_slots.keys():
		if not _desired.has(cell):
			_freed_out += 1
			_free_cell(cell)
		elif int(_desired[cell]) != int(_cell_slots[cell]["tier"]):
			_freed_tier += 1
			_free_cell(cell)
	# B1+B2：滑格时只丢弃边界带的打包/点集缓存。安全区内格点世界坐标未变，
	# 旧 pack 可以原样复用；不再每次跨 64m 全量重打包 2000–4000 个 cell。
	if _grid_dirty:
		for cell: Vector2i in _cell_pack.keys():
			var wp := Vector2((float(cell.x) + 0.5) * tile_size,
					(float(cell.y) + 0.5) * tile_size)
			if _grid_safe_rect.has_point(wp):
				continue
			_cell_pack.erase(cell)
			_cache.erase(cell)
			_cache_order.erase(cell)
	# 识别命中缓存的 cell，剩余进 worker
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
	# LRU 淘汰（只丢点集/打包数据，槽位表保留）
	if _cache.size() > cache_max_cells:
		while _cache_order.size() > cache_max_cells:
			var old: Vector2i = _cache_order.pop_front()
			_cache.erase(old)
			_cell_pack.erase(old)
	_busy = true
	_build_start_ms = t0
	_grid_ms = 0
	_grid_pre_ms = Time.get_ticks_msec() - t0
	_grid_queue_ms = 0
	_grid_cpu_ms = 0
	_worker_ms = 0
	_merge_ms = 0
	if _grid_dirty:
		_phase = 1
		_grid_submit_us = Time.get_ticks_usec()
		_grid_id = WorkerThreadPool.add_task(Callable(self, "_grid_thread"), true, "grass_grid")
	else:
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
func _pack_points(cell: Vector2i, tier: int, pts: PackedFloat32Array) -> PackedFloat32Array:
	var cap: int = _caps[tier]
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
		var q: Vector3 = _grid_query(wx, wz)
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
		var growth: float = _rt_growth(wx, wz) if height_coupling else 1.0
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


## 槽位入队上传：同一周期同一槽位只保留最终状态，避免 free + realloc 重复写。
func _mark_dirty(tier: int, slot: int) -> void:
	var marked: Dictionary = _dirty_set[tier]
	if marked.has(slot):
		return
	marked[slot] = true
	_dirty_slots[tier].append(slot)


func _free_cell(cell: Vector2i) -> void:
	var slot: Dictionary = _cell_slots.get(cell, {})
	if slot.is_empty():
		return
	var tier: int = int(slot["tier"])
	_freed_cells += 1
	_freed_slots += (slot["slots"] as PackedInt32Array).size()
	for s: int in (slot["slots"] as PackedInt32Array):
		var o: int = s * FLOATS_PER
		var pack: PackedFloat32Array = _tier_pack[tier]
		# 零缩放 = 退化三角形，不参与渲染；槽位进自由栈供后续 cell 复用
		pack[o] = 0.0
		pack[o + 1] = 0.0
		pack[o + 2] = 0.0
		pack[o + 3] = 0.0
		pack[o + 4] = 0.0
		pack[o + 5] = 0.0
		pack[o + 6] = 0.0
		pack[o + 7] = 0.0
		pack[o + 8] = 0.0
		_mark_dirty(tier, s)
		_free_slots[tier].append(s)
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
		out.append(_tier_write[tier])
		_tier_write[tier] += 1
	return out


func _merge_workers() -> void:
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
	# 为目标 cell 分配槽位并写缓冲
	_total = 0
	for cell: Vector2i in _build_cells:
		var tier: int = int(_desired[cell])
		var slot: Dictionary = _cell_slots.get(cell, {})
		if not slot.is_empty() and int(slot["tier"]) == tier:
			_total += (slot["slots"] as PackedInt32Array).size()
			continue
		var by_tier: Dictionary = _cell_pack.get(cell, {})
		if not by_tier.has(tier):
			continue
		var pack: PackedFloat32Array = by_tier[tier]
		var n: int = pack.size() / FLOATS_PER
		var slots: PackedInt32Array = _alloc_slots(tier, n)
		if slots.size() < n:
			continue
		_cell_slots[cell] = {"tier": tier, "slots": slots}
		_total += n
		var buf: PackedFloat32Array = _tier_pack[tier]
		for k in range(n):
			var s: int = slots[k]
			var src: int = k * FLOATS_PER
			var dst: int = s * FLOATS_PER
			for f in range(FLOATS_PER):
				buf[dst + f] = pack[src + f]
			_mark_dirty(tier, s)
	# 清掉不在视野内的 cell 缓存（保留槽位表待复用）
	for cell: Vector2i in _cell_pack.keys():
		if not _desired.has(cell):
			_cell_pack.erase(cell)
	_desired.clear()
	for t in range(TIER_COUNT):
		_mm[t].visible_instance_count = _tier_write[t]
	_phase = 0
	_busy = false
	_last_ms = Time.get_ticks_msec() - _build_start_ms


## 只上传脏槽位（P9 缓存核心：移动时不再整批重传 16 万株）。
## A1：逐帧轮转一档，单档吃满预算。每帧只让一块 MultiMesh 缓冲变脏，
##     避免四档同时重传带来的 GPU 带宽尖峰；同时 tier1/2/3 不再永久饿死。
func _apply_budget(budget_us: int) -> void:
	var t0: int = Time.get_ticks_usec()
	for k in range(TIER_COUNT):
		var tier: int = (_upload_tier + k) % TIER_COUNT
		var dirty: PackedInt32Array = _dirty_slots[tier]
		if _dirty_i[tier] >= dirty.size():
			continue
		var mm: MultiMesh = _mm[tier]
		var pack: PackedFloat32Array = _tier_pack[tier]
		var marked: Dictionary = _dirty_set[tier]
		while _dirty_i[tier] < dirty.size():
			if Time.get_ticks_usec() - t0 > budget_us:
				break
			var s: int = dirty[_dirty_i[tier]]
			var o: int = s * FLOATS_PER
			var basis: Basis = Basis(
				Vector3(pack[o], pack[o + 1], pack[o + 2]),
				Vector3(pack[o + 3], pack[o + 4], pack[o + 5]),
				Vector3(pack[o + 6], pack[o + 7], pack[o + 8]))
			var xf: Transform3D = Transform3D(basis, Vector3(pack[o + 9], pack[o + 10], pack[o + 11]))
			mm.set_instance_transform(s, xf)
			mm.set_instance_custom_data(s, Color(pack[o + 12], pack[o + 13], pack[o + 14], pack[o + 15]))
			marked.erase(s)
			_dirty_i[tier] += 1
		if _dirty_i[tier] >= dirty.size():
			dirty.clear()
			_dirty_i[tier] = 0
			marked.clear()
		_upload_tier = (tier + 1) % TIER_COUNT
		return  # 本帧只碰一档：多档同帧变脏会触发多块大缓冲重传



func _process(_delta: float) -> void:
	var focus: Vector3 = _camera_pos()
	var c: Vector2i = Vector2i(floori(focus.x / tile_size), floori(focus.z / tile_size))
	var cam: Camera3D = get_viewport().get_camera_3d()
	var turned: bool = false
	if cam != null and frustum_cull:
		var fwd: Vector3 = (-cam.global_transform.basis.z).normalized()
		turned = rad_to_deg(fwd.angle_to(_last_cull_fwd)) > cull_rotation_deg
	if (c != _center or turned) and not _busy:
		_start_rebuild(c, focus)
	for mat: ShaderMaterial in _mats:
		mat.set_shader_parameter("cam_pos", focus)
	if _busy:
		if _phase == 1 and WorkerThreadPool.is_task_completed(_grid_id):
			WorkerThreadPool.wait_for_task_completion(_grid_id)
			_grid_ms = Time.get_ticks_msec() - _build_start_ms
			_launch_workers()
		elif _phase == 2 and WorkerThreadPool.is_group_task_completed(_group_id):
			WorkerThreadPool.wait_for_group_task_completion(_group_id)
			_worker_ms = Time.get_ticks_msec() - _build_start_ms - _grid_ms
			var merge_t0: int = Time.get_ticks_msec()
			_merge_workers()
			_merge_ms = Time.get_ticks_msec() - merge_t0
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
					" gridpre=", _grid_pre_ms, " gridq=", _grid_queue_ms,
					" gridcpu=", _grid_cpu_ms,
					" hg=", _hg_cpu_ms, " dg=", _dg_cpu_ms,
					" hgnew=", _hg_new_pts, " hgreuse=", _hg_reuse_pts,
					" dgnew=", _dg_new_pts, " dgreuse=", _dg_reuse_pts,
					" hgfall=", _hg_fallback, " rings=[", _grid_rings, "]",
					" wctr=", _grid_world_ctr,
					" freed_cells=", _freed_cells, " freed_slots=", _freed_slots,
					" (tier=", _freed_tier, " out=", _freed_out, ")",
					" backlog=", _dirty_slots[0].size() + _dirty_slots[1].size()
							+ _dirty_slots[2].size() + _dirty_slots[3].size())
	_apply_budget(upload_budget_us)


func _exit_tree() -> void:
	if _phase == 1 and _grid_id >= 0:
		WorkerThreadPool.wait_for_task_completion(_grid_id)
	if _phase == 2 and _group_id >= 0:
		WorkerThreadPool.wait_for_group_task_completion(_group_id)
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
	set_process(active)
	for node: MultiMeshInstance3D in _nodes:
		node.visible = active


func stats() -> Dictionary:
	return {
		"total": _total,
		"tiers": [_mm[0].visible_instance_count, _mm[1].visible_instance_count,
			_mm[2].visible_instance_count, _mm[3].visible_instance_count],
		"busy": _busy,
		"packed": [_tier_write[0], _tier_write[1], _tier_write[2], _tier_write[3]],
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
		"dirty": [_dirty_slots[0].size(), _dirty_slots[1].size(),
			_dirty_slots[2].size(), _dirty_slots[3].size()],
	}
