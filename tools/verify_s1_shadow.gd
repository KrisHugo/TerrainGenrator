extends SceneTree
## S1 风格化草影验收（零额外 pass）：
## 1) 静态契约：grass_wind 自身两阶丛影（self_shadow_*）；toon_terrain GPU/CPU 两条路径
##    的地面草影（k_vnoise 复刻覆盖场、太阳投影、两阶 + 抖边、调色板 shadow 色、近景接触影）；
##    ToonStyle 集中数值表 + GrassScatter / TerrainWorld 注入。
## 2) 同机位开/关渲染对照（冻结草风与地形时间、钉住机位）：
##    - 平视草海：开影后下半屏变暗、天空不受影响；草自身影单独可见；
##    - 俯视中景：地面草影可见；反太阳方向后影分布改变（确实沿 sun_dir 投影）；
##    - 风摆：地形时间推进时地面草影轻动；草自身丛影随风漂移；
##    - 近景脚下：接触阴影让草根周围地面变暗。
## 帧率由 tools/diag_fps_move.gd 另行测量（S1 仅片元加噪声，无额外几何/pass）。
## 用法：Godot --path . --resolution 1280x720 --script res://tools/verify_s1_shadow.gd
## 截图输出：baseline/gpu_tier0/s1/（eye/ridge/feet 的 on/off）。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/gpu_tier0/s1"
const SPAWN_X: float = -94000.0
const SPAWN_Z: float = 170800.0
const HEADING: float = 0.4014257
const SUN_A: Vector3 = Vector3(-0.84, 0.32, -0.44)
const SUN_B: Vector3 = Vector3(0.84, 0.32, 0.44)

var _main: Node
var _world
var _player
var _sc
var _placed: bool = false
var _started: bool = false
var _f: int = 0
var _fails: int = 0
var _lines: Array[String] = []
var _pin_y: float = 0.0
var _grass_mats: Array[ShaderMaterial] = []
var _terrain_mats: Array[ShaderMaterial] = []


func _check(ok: bool, name: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + name + " : " + detail)
	print(("PASS " if ok else "FAIL "), name, " : ", detail)
	if not ok:
		_fails += 1


func _read(path: String) -> String:
	return FileAccess.get_file_as_string(path)


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)
	_player.set("_pitch", -0.10)
	var hud: Node = _main.get_node_or_null("HUD")
	if hud != null:
		(hud as CanvasLayer).visible = false


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _cam_cell() -> Vector2i:
	var p: Vector3 = _sc.call("_camera_pos")
	return Vector2i(floori(p.x / 8.0), floori(p.z / 8.0))


func _settled() -> bool:
	if _sc == null or not is_instance_valid(_sc):
		return false
	if not _rings_ready() or bool(_world.get("_decor_busy")):
		return false
	var st: Dictionary = _sc.stats()
	if bool(st.get("busy", true)) or not bool(st.get("gpu_ready", false)):
		return false
	if int(st.get("gpu_ring_missing", 99)) > 0 or int(st.get("gpu_dense_pending", 99)) > 0:
		return false
	var cam: Vector2i = _cam_cell()
	if Vector2i(st.get("gpu_cam_cell", Vector2i(99999, 99999))) != cam:
		return false
	for ring: Dictionary in _sc.get("_gpu_rings"):
		if (ring["origin"] as Vector2i) != cam or bool(ring["dirty"]):
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN_X, SPAWN_Z)
	_pin_y = maxf(gy, _world.sea) + 0.05
	_player.global_position = Vector3(SPAWN_X, maxf(gy, _world.sea) + 1.8, SPAWN_Z)
	_world.center = Vector2(SPAWN_X, SPAWN_Z)
	_world.recentre(true)


func _process(_d: float) -> bool:
	_f += 1
	if _f > 8000:
		print("S1_VERIFY timeout")
		quit(1)
		return true
	if _started:
		return false
	if _sc == null or not is_instance_valid(_sc):
		_sc = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		if _sc == null:
			var h: Node = _main.get_node_or_null("HighDensityGrass")
			if h != null:
				_sc = h.get("scatter")
	if _sc == null:
		return false
	if not _placed:
		_place()
		_placed = true
		return false
	if not _settled():
		return false
	_started = true
	_run()
	return false


func _wait(n: int) -> void:
	for i in range(n):
		await process_frame


func _cache_mats() -> void:
	_grass_mats.clear()
	for m: ShaderMaterial in _sc.get("_mats"):
		_grass_mats.append(m)
	_terrain_mats.clear()
	var tm: Variant = _world.get("_terrain_mat")
	if tm is ShaderMaterial:
		_terrain_mats.append(tm as ShaderMaterial)
	for r: Dictionary in _world.get("_rings"):
		for k: String in ["displace_mat", "cpu_mat"]:
			var m: ShaderMaterial = r.get(k) as ShaderMaterial
			if m != null and not _terrain_mats.has(m):
				_terrain_mats.append(m)


## 固定相机视角（只改姿态/高度，XZ 不动 → 草海中心无需重建）。
func _set_view(pitch: float, lift: float, heading: float) -> void:
	_player.set_physics_process(false)
	_player.set_process(false)
	_player.set("velocity", Vector3.ZERO)
	_player.global_position = Vector3(SPAWN_X, _pin_y + lift, SPAWN_Z)
	_player.rotation = Vector3(0.0, heading, 0.0)
	_player.set("_yaw", heading)
	_player.set("_pitch", pitch)
	var cam: Camera3D = _player.get_node("Camera3D")
	cam.position = Vector3(0.0, float(_player.get("eye_height")), 0.0)
	cam.rotation = Vector3(pitch, 0.0, 0.0)
	await _wait(3)
	# 地形节点 _process 已停（为冻结 time），手动同步相机位置给距离雾/草影距离淡出。
	var cp: Vector3 = cam.global_position
	for m in _terrain_mats:
		m.set_shader_parameter("cam_pos", cp)
	await _wait(1)


## 统一设置草影开关与时间（只改 uniform）。
## self_on=草自身丛影；ground_on=地面草影；contact_on=近景接触阴影；
## sun_v=覆盖地形 sun_dir（null 保持主题）；terrain_t/grass_t=冻结的时间。
func _apply(self_on: bool, ground_on: bool, contact_on: bool,
		sun_v: Variant = null, terrain_t: float = 7.0, grass_t: float = 7.0) -> void:
	var p: Dictionary = ToonStyle.SHADER_PARAMS
	for m in _grass_mats:
		m.set_shader_parameter("time_override", grass_t)
		m.set_shader_parameter("self_shadow_strength",
				float(p.get("grass_self_shadow_strength", 0.28)) if self_on else 0.0)
	for m in _terrain_mats:
		m.set_shader_parameter("grass_shadow_strength",
				float(p.get("grass_shadow_strength", 0.48)) if ground_on else 0.0)
		m.set_shader_parameter("grass_shadow_contact",
				float(p.get("grass_shadow_contact", 0.20)) if contact_on else 0.0)
		m.set_shader_parameter("time", terrain_t)
		if sun_v != null:
			m.set_shader_parameter("sun_dir", sun_v)


func _grab(path: String = "") -> Image:
	await _wait(2)
	RenderingServer.force_draw()
	var img: Image = root.get_texture().get_image()
	if path != "" and img != null:
		img.save_png(path)
	return img


## 区域差异统计（降采样到 320 宽，RGB 三通道平均）。
## signed = 平均(图a - 图b)，负值表示 a 比 b 暗；dark_frac = 三通道均暗 >6 的像素占比。
func _diff(a: Image, b: Image, y0: float, y1: float) -> Dictionary:
	var w0: int = a.get_width()
	var h0: int = a.get_height()
	var rx: int = 0
	var rw: int = w0
	var ry: int = clampi(int(y0 * float(h0)), 0, h0 - 1)
	var rh: int = clampi(int((y1 - y0) * float(h0)), 1, h0 - ry)
	var ra: Image = (a.get_region(Rect2i(rx, ry, rw, rh)) as Image)
	var rb: Image = (b.get_region(Rect2i(rx, ry, rw, rh)) as Image)
	ra.convert(Image.FORMAT_RGB8)
	rb.convert(Image.FORMAT_RGB8)
	var dw: int = 320
	var dh: int = maxi(1, int(round(float(dw) * float(rh) / float(rw))))
	ra.resize(dw, dh, Image.INTERPOLATE_BILINEAR)
	rb.resize(dw, dh, Image.INTERPOLATE_BILINEAR)
	var da: PackedByteArray = ra.get_data()
	var db: PackedByteArray = rb.get_data()
	var n: int = dw * dh
	var sum_abs: float = 0.0
	var sum_signed: float = 0.0
	var dark: int = 0
	for i in range(n):
		var o: int = i * 3
		var d0: int = int(da[o]) - int(db[o])
		var d1: int = int(da[o + 1]) - int(db[o + 1])
		var d2: int = int(da[o + 2]) - int(db[o + 2])
		sum_abs += (absf(float(d0)) + absf(float(d1)) + absf(float(d2))) / 3.0
		var s: float = float(d0 + d1 + d2) / 3.0
		sum_signed += s
		if s < -6.0:
			dark += 1
	return {
		"abs": sum_abs / float(n),
		"signed": sum_signed / float(n),
		"dark_frac": float(dark) / float(n),
	}


## 两组（on-off）差图之间的差异：验证 sun_dir 变化是否真的移动了草影分布。
func _diff_of_diffs(a1: Image, a0: Image, b1: Image, b0: Image, y0: float, y1: float) -> float:
	var w0: int = a1.get_width()
	var h0: int = a1.get_height()
	var ry: int = clampi(int(y0 * float(h0)), 0, h0 - 1)
	var rh: int = clampi(int((y1 - y0) * float(h0)), 1, h0 - ry)
	var regs: Array[Image] = []
	for img: Image in [a1, a0, b1, b0]:
		var r: Image = (img.get_region(Rect2i(0, ry, w0, rh)) as Image)
		r.convert(Image.FORMAT_RGB8)
		var dh: int = maxi(1, int(round(320.0 * float(rh) / float(w0))))
		r.resize(320, dh, Image.INTERPOLATE_BILINEAR)
		regs.append(r)
	var d: Array[PackedByteArray] = []
	for r: Image in regs:
		d.append(r.get_data())
	var n: int = 320 * regs[0].get_height()
	var acc: float = 0.0
	for i in range(n):
		var o: int = i * 3
		var la: float = (float(d[0][o]) + float(d[0][o + 1]) + float(d[0][o + 2])) \
				- (float(d[1][o]) + float(d[1][o + 1]) + float(d[1][o + 2]))
		var lb: float = (float(d[2][o]) + float(d[2][o + 1]) + float(d[2][o + 2])) \
				- (float(d[3][o]) + float(d[3][o + 1]) + float(d[3][o + 2]))
		acc += absf(la - lb) / 3.0
	return acc / float(n)


func _static_checks() -> void:
	var gw: String = _read("res://shaders/grass_wind.gdshader")
	var ts: String = _read("res://shaders/toon_terrain.gdshader")
	var tc: String = _read("res://shaders/toon_terrain_cpu.gdshader")
	var gs: String = _read("res://scripts/GrassScatter.gd")
	var tw: String = _read("res://scripts/TerrainWorld.gd")
	var sty: String = _read("res://scripts/ToonStyle.gd")
	_check(gw.contains("self_shadow_strength") and gw.contains("self_shadow_scale")
			and gw.contains("self_shadow_sway"), "self_uniforms",
			"grass_wind 有自身丛影强度/尺度/漂移 3 个 uniform")
	_check(gw.contains("sc_l1") and gw.contains("sc_l2") and gw.contains("sdrop"),
			"self_two_tiers", "grass_wind 丛影为两阶色块（sc_l1/sc_l2），不是连续渐变")
	_check(gw.contains("self_shadow_sway") and gw.contains("ssp = v_world * self_shadow_scale"),
			"self_sway_coord", "丛影采样坐标随风漂移（世界低频 + 风向）")
	_check(ts.contains("uniform float grass_shadow_strength")
			and ts.contains("grass_shadow_contact") and ts.contains("grass_shadow_proj")
			and ts.contains("uniform int map_seed"), "terrain_uniforms",
			"toon_terrain 有草影强度/接触影/投影系数/地图 seed uniform")
	_check(ts.contains("float k_vnoise(vec2 p, int sd)") and ts.contains("k_hash2")
			and ts.contains("map_seed + 1201") and ts.contains("map_seed + 1202"),
			"terrain_cover_replica", "地面草影复刻 CoverageField 覆盖噪声（同 seed 偏移 1201/1202）")
	_check(ts.contains("v_wpos.xz + sh_sh * sh_len")
			and ts.contains("v_wpos.xz - sun_h * sh_len") == false
			and ts.contains("sh_sh") and ts.contains("1.0 / max(sun.y"),
			"terrain_sun_projection", "地面草影沿 sun_dir 水平方向投影采样（1/tan 高度角）")
	_check(ts.contains("sh_s1") and ts.contains("sh_s2") and ts.contains("bayer4(FRAGCOORD.xy)"),
			"terrain_two_tiers_dither", "地面草影两阶量化 + 屏幕空间 4x4 bayer 抖边")
	_check(ts.contains("palette_color(biome, 0)") and ts.contains("sh_tint = mix(col * 0.64"),
			"terrain_shadow_color", "地面草影暗部混入调色板 shadow 色且保留局部色相")
	_check(ts.contains("sh_root") and ts.contains("sh_contact") and ts.contains("sh_near"),
			"terrain_contact", "近景草根接触阴影（按密度 + 细碎根影 + 近距淡出）")
	_check(ts.contains("sh_wind = sin(time * 1.15"), "terrain_sway",
			"地面草影跟随阵风轻摆（time + 风向相位）")
	_check(tc.contains("float k_vnoise") and tc.contains("sh_contact") and tc.contains("sh_s2"),
			"cpu_terrain_sync", "CPU 回退地形着色器同步同一套草影")
	_check(sty.contains("\"grass_self_shadow_strength\"") and sty.contains("\"grass_self_shadow_scale\"")
			and sty.contains("\"grass_self_shadow_sway\"") and sty.contains("\"grass_shadow_strength\"")
			and sty.contains("\"grass_shadow_contact\"") and sty.contains("\"grass_shadow_proj\""),
			"style_params", "ToonStyle.SHADER_PARAMS 单点调参表含 S1 全部 6 项")
	_check(gs.contains("self_shadow_strength") and gs.contains("self_shadow_scale")
			and gs.contains("self_shadow_sway"), "grass_inject",
			"GrassScatter.apply_theme 向草材质注入自身影参数")
	_check(tw.contains("\"map_seed\"") and tw.contains("\"cover_bias\"") and tw.contains("grass_shadow_proj"),
			"terrain_inject", "TerrainWorld 注入 seed/覆盖阈值/草影参数")
	# S3：草影仍是零额外 pass（草不投影），但地形已按 S2 计划改真方向光受影：
	# 自定义 light() 读 shadow map 可见度 + 双色打包，暗部与 S1 共用同一冷暗配方。
	_check(ts.contains("render_mode cull_back, fog_disabled, depth_draw_opaque, ambient_light_disabled")
			and not ts.contains("render_mode unshaded")
			and ts.contains("void light()") and ts.contains("cast_shadow_strength")
			and tc.contains("void light()") and tc.contains("cast_shadow_strength")
			and not gw.contains("cast_shadow")
			and gw.contains("void light()") and gw.contains("shadow_ratio"),
			"no_extra_pass", "S3：草影无额外 pass（草不投影）；地形/草改真方向光受影，暗部与 S1 草影同配方")


func _run() -> void:
	_static_checks()
	_world.set_process(false)
	_cache_mats()

	# ---------------- 1) 平视草海：整体 / 自身影 / 天空不变 ----------------
	await _set_view(-0.10, 0.0, HEADING)
	_apply(false, false, false)
	var eye_off: Image = await _grab(OUT + "/eye_off.png")
	# 相邻帧基线：云/水面仍按实时动画，用连续两次同参数抓图量化“与本影无关”的背景噪声。
	var eye_off2: Image = await _grab("")
	var sky_base: float = float(_diff(eye_off2, eye_off, 0.0, 0.18)["abs"])
	_apply(false, true, true)
	var eye_ground: Image = await _grab("")
	_apply(true, false, false)
	var eye_self: Image = await _grab("")
	_apply(true, true, true)
	var eye_on: Image = await _grab(OUT + "/eye_on.png")

	var eye_sky_lim: float = maxf(0.05, sky_base * 1.8 + 0.05)
	var d_all: Dictionary = _diff(eye_on, eye_off, 0.45, 1.0)
	var d_all_top: Dictionary = _diff(eye_on, eye_off, 0.0, 0.18)
	var d_self: Dictionary = _diff(eye_self, eye_off, 0.45, 1.0)
	var d_self_top: Dictionary = _diff(eye_self, eye_off, 0.0, 0.18)
	var d_gr: Dictionary = _diff(eye_ground, eye_off, 0.45, 1.0)
	_check(float(d_all["signed"]) < -0.35 and float(d_all["signed"]) > -14.0,
			"eye_darkens", "平视开全影下半屏变暗 signed=%.2f abs=%.2f dark_frac=%.3f" % [
				float(d_all["signed"]), float(d_all["abs"]), float(d_all["dark_frac"])])
	_check(float(d_all_top["abs"]) <= eye_sky_lim,
			"eye_sky_untouched", "平视上半屏（天空）差异不超过云动画基线 abs=%.4f base=%.4f lim=%.4f" % [
				float(d_all_top["abs"]), sky_base, eye_sky_lim])
	_check(float(d_self["signed"]) < -0.2,
			"eye_self_visible", "草自身丛影单独可见（下半屏 signed=%.2f >%d%% 暗像素）" % [
				float(d_self["signed"]), int(float(d_self["dark_frac"]) * 100.0)])
	_check(float(d_self_top["abs"]) <= eye_sky_lim,
			"eye_self_sky_untouched", "草自身影不影响天空 abs=%.4f base=%.4f lim=%.4f" % [
				float(d_self_top["abs"]), sky_base, eye_sky_lim])
	_check(float(d_gr["abs"]) > 0.2,
			"eye_ground_present", "平视时地面/接触影也有贡献 abs=%.2f" % float(d_gr["abs"]))

	# ---------------- 2) 俯视中景：地面草影 + 太阳方向 + 风摆 ----------------
	await _set_view(-0.18, 18.0, HEADING)
	_apply(false, false, false, SUN_A)
	var r_off: Image = await _grab(OUT + "/ridge_off.png")
	_apply(false, true, true, SUN_A)
	var r_g_on_a: Image = await _grab(OUT + "/ridge_on.png")
	_apply(true, true, true, SUN_A)
	var r_all: Image = await _grab("")
	var dr_g: Dictionary = _diff(r_g_on_a, r_off, 0.45, 0.95)
	var dr_all: Dictionary = _diff(r_all, r_off, 0.45, 0.95)
	_check(float(dr_g["abs"]) > 0.35 and float(dr_g["signed"]) < -0.25,
			"ridge_ground_visible", "俯视中景地面草影可见 abs=%.2f signed=%.2f dark_frac=%.3f" % [
				float(dr_g["abs"]), float(dr_g["signed"]), float(dr_g["dark_frac"])])
	_check(float(dr_all["abs"]) > float(dr_g["abs"]),
			"ridge_all_more", "俯视叠加草自身影后差异更大（%.2f > %.2f）" % [
				float(dr_all["abs"]), float(dr_g["abs"])])

	# 太阳反方向：开/关差图分布应改变。
	_apply(false, false, false, SUN_B)
	var r_off_b: Image = await _grab("")
	_apply(false, true, true, SUN_B)
	var r_on_b: Image = await _grab("")
	var dr_b: Dictionary = _diff(r_on_b, r_off_b, 0.45, 0.95)
	var shift: float = _diff_of_diffs(r_g_on_a, r_off, r_on_b, r_off_b, 0.45, 0.95)
	_check(float(dr_b["abs"]) > 0.35 and shift > 0.35,
			"sun_dir_projects", "反转太阳水平方向后草影分布改变（shift=%.2f，B 差=%.2f）" % [
				shift, float(dr_b["abs"])])

	# 风摆：地形时间 7 → 9，仅地面影开。
	_apply(false, true, true, SUN_A, 7.0)
	var r_t7: Image = await _grab("")
	_apply(false, true, true, SUN_A, 9.0)
	var r_t9: Image = await _grab("")
	var dr_sway: Dictionary = _diff(r_t9, r_t7, 0.45, 0.95)
	_check(float(dr_sway["abs"]) > 0.04 and float(dr_sway["abs"]) < 4.0,
			"ground_sway", "地形时间推进 2s 地面草影轻动（abs=%.3f）" % float(dr_sway["abs"]))

	# 草自身丛影随风：草时间 7 → 9（关地面影）。
	_apply(true, false, false, null, 7.0, 7.0)
	var eye_t7: Image = await _grab("")
	var eye_t7b: Image = await _grab("")
	var sway_base: float = float(_diff(eye_t7b, eye_t7, 0.0, 0.18)["abs"])
	_apply(true, false, false, null, 7.0, 9.0)
	var eye_t9: Image = await _grab("")
	var d_ssway: Dictionary = _diff(eye_t9, eye_t7, 0.45, 1.0)
	var d_ssway_top: Dictionary = _diff(eye_t9, eye_t7, 0.0, 0.18)
	var sway_lim: float = maxf(0.05, sway_base * 1.8 + 0.05)
	_check(float(d_ssway["abs"]) > 0.10 and float(d_ssway["abs"]) < 8.0,
			"self_sway", "草自身丛影随时间漂移（abs=%.3f）" % float(d_ssway["abs"]))
	_check(float(d_ssway_top["abs"]) <= sway_lim,
			"self_sway_sky", "草自身影漂移不影响天空 abs=%.4f base=%.4f lim=%.4f" % [
				float(d_ssway_top["abs"]), sway_base, sway_lim])

	# ---------------- 3) 近景脚下：接触阴影 ----------------
	await _set_view(-0.55, 0.0, 2.2)
	_apply(false, false, false)
	var f_off: Image = await _grab(OUT + "/feet_off.png")
	var f_off2: Image = await _grab("")
	var feet_base: float = float(_diff(f_off2, f_off, 0.0, 0.12)["abs"])
	_apply(false, false, true)
	var f_contact: Image = await _grab("")
	_apply(false, true, true)
	var f_ground: Image = await _grab("")
	_apply(true, true, true)
	var f_on: Image = await _grab(OUT + "/feet_on.png")
	var df_c: Dictionary = _diff(f_contact, f_off, 0.30, 1.0)
	var df_c_top: Dictionary = _diff(f_contact, f_off, 0.0, 0.12)
	var df_gr: Dictionary = _diff(f_ground, f_off, 0.30, 1.0)
	var df_all: Dictionary = _diff(f_on, f_off, 0.30, 1.0)
	var feet_lim: float = maxf(0.05, feet_base * 1.8 + 0.05)
	_check(float(df_c["signed"]) < -0.8 and float(df_c["dark_frac"]) > 0.012,
			"contact_visible", "俯视脚下接触影使草根地面变暗 signed=%.2f dark_frac=%.3f" % [
				float(df_c["signed"]), float(df_c["dark_frac"])])
	_check(float(df_c_top["abs"]) <= feet_lim,
			"contact_local", "接触影只作用于地面（上方草叶/远景与基线相当）abs=%.4f base=%.4f lim=%.4f" % [
				float(df_c_top["abs"]), feet_base, feet_lim])
	_check(float(df_gr["signed"]) < -1.0,
			"feet_ground_shadow", "脚下视角地面草影也生效 signed=%.2f" % float(df_gr["signed"]))
	_check(float(df_all["signed"]) < -1.0,
			"feet_all_shadow", "脚下全影叠加变暗 signed=%.2f abs=%.2f" % [
				float(df_all["signed"]), float(df_all["abs"])])

	# ---------------- 4) 高位俯视对照图 ----------------
	await _set_view(-0.35, 45.0, HEADING)
	_apply(false, false, false)
	var h_off: Image = await _grab(OUT + "/high_off.png")
	_apply(true, true, true)
	var h_on: Image = await _grab(OUT + "/high_on.png")
	var dh_all: Dictionary = _diff(h_on, h_off, 0.35, 1.0)
	_check(float(dh_all["abs"]) > 0.8 and float(dh_all["signed"]) < -0.4,
			"high_view_visible", "高位俯视草影可见 signed=%.2f abs=%.2f" % [
				float(dh_all["signed"]), float(dh_all["abs"])])

	# ---------------- 写报告 ----------------
	var fp: FileAccess = FileAccess.open("E:/GodotProjects/TerrainGenrator/baseline/gpu_tier0/s1_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("S1 风格化草影验收（零额外 pass）\n\n")
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.store_string("\n总判定: " + ("通过" if _fails == 0 else "失败") + "\n")
		fp.close()
	print("S1_VERIFY n=%d fail=%d" % [_lines.size(), _fails])
	quit(0 if _fails == 0 else 1)
