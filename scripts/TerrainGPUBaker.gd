class_name TerrainGPUBaker
extends RefCounted
## 全环纯函数高度的 GPU 烘焙器（方案 A，近环也走基础高度烘焙）。
## 只在【主线程】调用：RenderingDevice 不保证工作线程安全。
## 输出 n×n×5 个 vec4：每顶点的 (h,ocean,temp,moist) + 4 个法线梯度基础高度。
## 失败时返回 null，调用方自动回退到 CPU 纯函数路径，不影响可玩性。

static var _rd: RenderingDevice
static var _shader: RID
static var _pipeline: RID
static var _initialized: bool = false
static var _failed: bool = false
static var _last_error: String = ""
## P1-1 提交窗口：Godot 4.7 不允许 device 处于 submitted 状态时再次 submit。
## 一批 job 从 submit 到全部 readback/cancel 期间 window 保持关闭。
static var _submitted: bool = false
static var _synced: bool = false
static var _outstanding: int = 0

## 与 shaders/terrain_bake.glsl 顶部 U 索引表严格一致。
static func _params(seed: int, p: Dictionary, cx: float, cz: float,
		step: float, n: int, grad_step: float, sea_level: float,
		island: Variant) -> PackedFloat32Array:
	var a: PackedFloat32Array = PackedFloat32Array()
	a.resize(98)
	a[0] = float(n); a[1] = cx; a[2] = cz; a[3] = step; a[4] = float(seed)
	a[5] = float(p["warp_amp"]); a[6] = float(p["warp_l"]); a[7] = float(p["fbm_rot"])
	a[8] = float(p["mega_l"]); a[9] = float(p["mega_oct"])
	a[10] = float(p["mega_contrast"]); a[11] = float(p["mega_cont"])
	a[12] = float(p["mega_ridge"]); a[13] = float(p["mega_trench"])
	a[14] = float(p["meso_l"]); a[15] = float(p["meso_oct"])
	a[16] = float(p["meso_contrast"]); a[17] = float(p["meso_cont"])
	a[18] = float(p["cont_l"]); a[19] = float(p["cont_oct"])
	a[20] = float(p["cont_amp"]); a[21] = float(p["land_edge"])
	var to: Array = p["temp_off"]
	var mo: Array = p["moist_off"]
	a[22] = float(p["temp_l"]); a[23] = float(p["temp_oct"])
	a[24] = float(to[0]); a[25] = float(to[1])
	a[26] = float(p["moist_l"]); a[27] = float(p["moist_oct"])
	a[28] = float(mo[0]); a[29] = float(mo[1])
	a[30] = float(p["climate_grad_scale"])
	a[31] = float(p["hill_l"]); a[32] = float(p["hill_oct"]); a[33] = float(p["hill_amp"])
	a[34] = float(p["mtn_l"]); a[35] = float(p["mtn_amp"]); a[36] = float(p["mtn_comp"])
	a[37] = float(p["mtn_mask_l"]); a[38] = float(p["mtn_mask_oct"])
	a[39] = float(p["mtn_hot"]); a[40] = float(p["mtn_dry"]); a[41] = float(p["mtn_soft"])
	a[42] = float(p["orogeny_amp"]); a[43] = float(p["orogeny_ridge"])
	a[44] = float(p["trench_l"]); a[45] = float(p["trench_amp"]); a[46] = float(p["trench_comp"])
	a[47] = float(p["erode_l"]); a[48] = float(p["erode_oct"])
	a[49] = float(p["erode_lac"]); a[50] = float(p["erode_gain"])
	a[51] = float(p["erode_damp"]); a[52] = float(p["erode_rot"])
	a[53] = float(p["erode_amp"]); a[54] = float(p["erode_hot"])
	a[55] = float(p["erode_dry"]); a[56] = float(p["erode_soft"])
	a[57] = float(p["plat_l"]); a[58] = float(p["plat_oct"])
	a[59] = float(p["plat_thr"]); a[60] = float(p["plat_width"]); a[61] = float(p["plat_amp"])
	a[62] = float(p["plat_cool"]); a[63] = float(p["plat_wet"]); a[64] = float(p["plat_soft"])
	a[65] = float(p["detail_l"]); a[66] = float(p["detail_oct"]); a[67] = float(p["detail_amp"])
	a[68] = 1.0 if bool(p["river_on"]) else 0.0
	a[69] = float(p["river_l"]); a[70] = float(p["river_oct"])
	a[71] = float(p["river_lo"]); a[72] = float(p["river_w"]); a[73] = float(p["river_amp"])
	a[74] = float(p["river_warp_l"]); a[75] = float(p["river_warp_amp"])
	a[76] = float(p["river_dry"]); a[77] = float(p["river_soft"])
	a[78] = float(p["river_ceil"]); a[79] = float(p["river_soft_h"]); a[80] = float(p["river_floor"])
	a[81] = grad_step; a[82] = sea_level
	a[83] = float(p["mega_amp"]); a[84] = float(p["meso_amp"])
	# 岛屿遮罩（TerrainParams.island_cfg）：近环也要走 GPU 烘焙，必须把
	# mask_at / shape_base 用到的一组参数完整传进着色器。
	if island == null:
		a[85] = 0.0
	else:
		var ic: Dictionary = island as Dictionary
		a[85] = 1.0
		a[86] = float(ic["tag_l"]); a[87] = float(ic["tag_oct"])
		a[88] = float(ic["tag_seed"]); a[89] = float(ic["thr"])
		a[90] = float(ic["soft"]); a[91] = float(ic["plateau"])
		a[92] = float(ic["amp_l"]); a[93] = float(ic["amp_oct"])
		a[94] = float(ic["amp_seed"]); a[95] = float(ic["amp_thr"])
		a[96] = float(ic["amp_soft"]); a[97] = float(ic["sea_soft"])
	return a


static func available() -> bool:
	return initialize()


static func initialize() -> bool:
	if _initialized:
		return not _failed
	if _failed:
		return false
	# 必须用本地设备：RenderingServer 的共享设备不允许主线程 submit/sync。
	_rd = RenderingServer.create_local_rendering_device()
	if _rd == null:
		_fail("没有可用的 RenderingDevice")
		return false
	var f: FileAccess = FileAccess.open("res://shaders/terrain_bake.glsl", FileAccess.READ)
	if f == null:
		_fail("无法读取 shaders/terrain_bake.glsl")
		return false
	var code: String = f.get_as_text()
	f.close()
	var src: RDShaderSource = RDShaderSource.new()
	src.language = RenderingDevice.SHADER_LANGUAGE_GLSL
	src.source_compute = code
	var spirv: RDShaderSPIRV = _rd.shader_compile_spirv_from_source(src)
	var err: String = spirv.get_stage_compile_error(RenderingDevice.SHADER_STAGE_COMPUTE)
	if err != "":
		_fail("GLSL 编译失败: " + err.substr(0, 400))
		return false
	_shader = _rd.shader_create_from_spirv(spirv)
	if not _shader.is_valid():
		_fail("shader_create_from_spirv 失败")
		return false
	_pipeline = _rd.compute_pipeline_create(_shader)
	_initialized = true
	return true


static func _fail(msg: String) -> void:
	_failed = true
	_last_error = msg
	push_warning("TerrainGPUBaker 不可用，地形烘焙回退 CPU: " + msg)


static func last_error() -> String:
	return _last_error


static func shutdown() -> void:
	if _rd == null:
		return
	if _pipeline.is_valid():
		_rd.free_rid(_pipeline)
	if _shader.is_valid():
		_rd.free_rid(_shader)
	_pipeline = RID()
	_shader = RID()
	_rd = null
	_initialized = false
	_failed = false
	_submitted = false
	_synced = false
	_outstanding = 0


## P1-1 异步链第一步：只分配 buffer + 打包参数，不 dispatch / submit / sync。
## Godot 4.7 的 RenderingDevice 不允许“已 submit 未 sync”时再次 submit，
## 所以整批 job 必须先 prepare，再由 submit_jobs() 一次性提交。
## GPU 不可用时返回 null（调用方走 CPU 回退）。
static func begin_bake(seed: int, p: Dictionary, cx: float, cz: float,
		step: float, n: int, grad_step: float, sea_level: float = 0.0,
		island: Variant = null) -> Variant:
	if not initialize():
		return null
	var params: PackedFloat32Array = _params(seed, p, cx, cz, step, n, grad_step,
			sea_level, island)
	var zeros: PackedByteArray = PackedByteArray()
	zeros.resize(n * n * 5 * 16)
	var out_buf: RID = _rd.storage_buffer_create(zeros.size(), zeros)
	var param_buf: RID = _rd.storage_buffer_create(params.size() * 4, params.to_byte_array())
	var u_out: RDUniform = RDUniform.new()
	u_out.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	u_out.binding = 0
	u_out.add_id(out_buf)
	var u_par: RDUniform = RDUniform.new()
	u_par.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	u_par.binding = 1
	u_par.add_id(param_buf)
	var uset: RID = _rd.uniform_set_create([u_out, u_par], _shader, 0)
	return {
		"out_buf": out_buf, "param_buf": param_buf, "uset": uset,
		"n": n, "frame": -1, "submitted": false,
	}


## P1-1 异步链第二步：把一批 prepared job 放进同一个 compute list，一次 submit。
## 同一 compute list 内可多次 dispatch + 绑定不同 uniform set（已实测）。
static func submit_jobs(jobs: Array) -> void:
	if jobs.is_empty() or _rd == null:
		return
	# 上一批还在飞：本帧不提交。调用方每帧重试，等窗口打开后整批补交。
	# 这样不需要在 submit 路径上 sync，sync 仍只发生在 readback 里。
	if _submitted:
		return
	var cl: int = _rd.compute_list_begin()
	var count: int = 0
	for jv in jobs:
		var jd: Dictionary = jv as Dictionary
		var n: int = int(jd.get("n", 0))
		var uset: RID = jd.get("uset", RID())
		if n <= 0 or not uset.is_valid():
			continue
		_rd.compute_list_bind_compute_pipeline(cl, _pipeline)
		_rd.compute_list_bind_uniform_set(cl, uset, 0)
		_rd.compute_list_dispatch(cl, ceili(float(n) / 8.0),
				ceili(float(n * 5) / 8.0), 1)
		jd["frame"] = Engine.get_process_frames()
		jd["submitted"] = true
		count += 1
	_rd.compute_list_end()
	if count <= 0:
		return
	_rd.submit()
	_submitted = true
	_synced = false
	_outstanding = count


## P1-1 异步链第二步：从已提交至少一帧的 job 读回结果并解析。
## buffer_get_data 内含同步，但此时 GPU 早已算完，等待接近 0；调用方每帧限 1 个，
## 把原本 7 连 sync 的主线程尖峰摊到多帧。返回 null 表示失败（回退 CPU）。
static func finish_bake(job: Dictionary) -> Variant:
	if _rd == null or job.is_empty():
		return null
	# 未提交的 job 缓冲仍是创建时的全 0，读回会得到假数据。
	# 正常路径由 job_ready() 过滤；这里再兜一层，防止同步兼容入口误用。
	if not bool(job.get("submitted", false)):
		return null
	var out_buf: RID = job.get("out_buf", RID())
	var n: int = int(job.get("n", 0))
	if not out_buf.is_valid() or n <= 0:
		return null
	# 必须先 sync 再读：Godot 4.7 的 buffer_get_data() 不保证等待 compute 完成，
	# 未同步时直接读会得到全 0（表现为地形整环掉到海平面，和邻环形成断崖）。
	# 一批 job 只需同步一次，后续 job 直接读即可。
	_ensure_synced()
	var raw: PackedByteArray = _rd.buffer_get_data(out_buf)
	_release_job(job)
	var uset: RID = job.get("uset", RID())
	var param_buf: RID = job.get("param_buf", RID())
	if uset.is_valid():
		_rd.free_rid(uset)
	if param_buf.is_valid():
		_rd.free_rid(param_buf)
	_rd.free_rid(out_buf)
	if raw.size() < n * n * 5 * 16:
		return null
	return _parse_raw(raw, n)


## 丢弃一个尚未取回的 job（epoch 作废 / 场景销毁），只释放 RID 不读回。
static func cancel_bake(job: Dictionary) -> void:
	if _rd == null or job.is_empty():
		return
	# 已提交的 batch 必须先等 GPU 结束，再释放它正在写入的 buffer。
	if bool(job.get("submitted", false)):
		_ensure_synced()
	_release_job(job)
	var uset: RID = job.get("uset", RID())
	var param_buf: RID = job.get("param_buf", RID())
	var out_buf: RID = job.get("out_buf", RID())
	if uset.is_valid():
		_rd.free_rid(uset)
	if param_buf.is_valid():
		_rd.free_rid(param_buf)
	if out_buf.is_valid():
		_rd.free_rid(out_buf)


## 同步烘焙（兼容入口 / CPU 回退对照用）：提交后立即取回，会阻塞主线程。
## 运行时流式路径请用 begin_bake/finish_bake 异步链，勿调用本函数。
static func bake(seed: int, p: Dictionary, cx: float, cz: float,
		step: float, n: int, grad_step: float, sea_level: float = 0.0,
		island: Variant = null) -> Variant:
	var job: Variant = begin_bake(seed, p, cx, cz, step, n, grad_step, sea_level, island)
	if job == null:
		return null
	submit_jobs([job])
	return finish_bake(job as Dictionary)


## 当前 batch 只同步一次；buffer_get_data() 本身不会等待 compute。
static func _ensure_synced() -> void:
	if _rd != null and _submitted and not _synced:
		_rd.sync()
		_synced = true


## 归还一个已提交 job 的窗口配额。整批归零时 GPU 已同步完毕，可以安全再 submit。
static func _release_job(job: Dictionary) -> void:
	if not bool(job.get("submitted", false)):
		return
	job["submitted"] = false
	_outstanding = maxi(_outstanding - 1, 0)
	if _outstanding == 0:
		_submitted = false
		_synced = false


## job 是否已提交并跨过至少一帧（保证 compute 有时间在 GPU 上完成）。
## 关键：frame == -1 表示 submit_jobs() 因上一批还在飞而拒绝了本次提交，
## 此时缓冲从未被 GPU 写过，绝不能当“已完成”去 readback，否则整环高度全 0，
## 与邻环形成数百米断崖。调用方下一帧会重试提交。
static func job_ready(job: Dictionary) -> bool:
	var submitted: int = int(job.get("frame", -1))
	if submitted < 0:
		return false
	return Engine.get_process_frames() > submitted


static func _parse_raw(raw: PackedByteArray, n: int) -> Variant:
	var vals: PackedFloat32Array = raw.to_float32_array()
	var h: PackedFloat32Array = PackedFloat32Array()
	var ocean: PackedByteArray = PackedByteArray()
	var temp: PackedFloat32Array = PackedFloat32Array()
	var moist: PackedFloat32Array = PackedFloat32Array()
	var hxm: PackedFloat32Array = PackedFloat32Array()
	var hxp: PackedFloat32Array = PackedFloat32Array()
	var hzm: PackedFloat32Array = PackedFloat32Array()
	var hzp: PackedFloat32Array = PackedFloat32Array()
	h.resize(n * n); ocean.resize(n * n); temp.resize(n * n); moist.resize(n * n)
	hxm.resize(n * n); hxp.resize(n * n); hzm.resize(n * n); hzp.resize(n * n)
	for k in range(n * n):
		var b: int = k * 20
		h[k] = vals[b]
		ocean[k] = 1 if vals[b + 1] > 0.5 else 0
		temp[k] = vals[b + 2]
		moist[k] = vals[b + 3]
		hxm[k] = vals[b + 4]
		hxp[k] = vals[b + 8]
		hzm[k] = vals[b + 12]
		hzp[k] = vals[b + 16]
	return {
		"h": h, "ocean": ocean, "temp": temp, "moist": moist,
		"hxm": hxm, "hxp": hxp, "hzm": hzm, "hzp": hzp,
	}
