extends SceneTree
## S3 验收：S2 计划里的「真方向光阴影」落地 + S1 风格化草影与真阴影色调对齐 + 远景统一。
##
## 1) 静态契约：
##    - 地形 GPU/CPU 双路径去掉 unshaded，改 ambient_light_disabled + 双色打包
##      (ALBEDO=亮部增量, EMISSION=暗部底色) + 自定义 light() 读 shadow map 可见度；
##      真阴影暗部 cast_tint 与 S1 地面草影 sh_tint 同一配方、同一强度。
##    - 草海改 lit：ambient_light_disabled + light() 影内用 shadow_ratio 冷暗辐照度
##      （乘太阳色/能量 → 黄昏/夜晚同步），自身丛影冷偏与真阴影色相一致；草仍不投影。
##    - 方向光朝向修复（指向太阳 d → look_at(pos - d)）、Sun 阴影参数、
##      树/石投影、水面关闭投影、参数集中 ToonStyle 并注入。
##    - 远景统一：草地层改按适生（群系/坡度/海拔）铺开（g_pres_suit），不再被 85m
##      覆盖疏密切出硬边跳回深绿基础群系色。
## 2) 动态渲染（真实 Main.tscn，冻结草风/地形时间、钉机位）：
##    - 昼夜：平视草地 day/dusk/night 亮度递减、黄昏偏暖、夜晚偏冷蓝。
##    - 远景俯视 day/dusk/night：密草区（L2 几何）与外侧 L3 草地层同色系
##      （G/R、B/G 差小、亮度过渡自然；白天地面不再是深绿基础群系色）。
##    - 真阴影落在地形 L3 层：悬空遮挡板投下方块影，测线性压暗比与冷蓝偏色。
##    - 真阴影落在草海：遮挡板投下的影与地形真阴影每通道差值 ≤ 0.06；
##      S1 自身丛影最深色、地面草影强度与真阴影同深度同色相（解析+实测）。
## 截图输出：baseline/s3_verify/；报告：baseline/s3_verify/report.txt
## 用法：Godot --path . --resolution 1280x720 --script res://tools/verify_s3_light.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/s3_verify"
const REPORT := "E:/GodotProjects/TerrainGenrator/baseline/s3_verify/report.txt"
const SPAWN_X: float = -94000.0
const SPAWN_Z: float = 170800.0
const HEADING: float = 0.4014257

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
var _lin: PackedFloat32Array = PackedFloat32Array()


func _check(ok: bool, name: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + name + " : " + detail)
	print(("PASS " if ok else "FAIL "), name, " : ", detail)
	if not ok:
		_fails += 1


func _read(path: String) -> String:
	return FileAccess.get_file_as_string(path)


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	_lin.resize(256)
	for i in range(256):
		_lin[i] = pow(float(i) / 255.0, 2.2)
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	var hud: Node = _main.get_node_or_null("HUD")
	if hud != null:
		(hud as CanvasLayer).visible = false


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _settled() -> bool:
	if _sc == null or not is_instance_valid(_sc):
		return false
	if not _rings_ready() or bool(_world.get("_decor_busy")):
		return false
	var st: Dictionary = _sc.stats()
	if bool(st.get("busy", true)) or not bool(st.get("gpu_ready", false)) or int(st.get("total", 0)) <= 0:
		return false
	if int(st.get("gpu_ring_missing", 99)) > 0 or int(st.get("gpu_dense_pending", 99)) > 0:
		return false
	var p: Vector3 = _sc.call("_camera_pos")
	var cam := Vector2i(floori(p.x / 8.0), floori(p.z / 8.0))
	if Vector2i(st.get("gpu_cam_cell", Vector2i(99999, 99999))) != cam:
		return false
	for ring: Dictionary in _sc.get("_gpu_rings"):
		if (ring["origin"] as Vector2i) != cam or bool(ring["dirty"]):
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN_X, SPAWN_Z)
	_pin_y = maxf(gy, _world.sea) + 0.05
	_player.set_physics_process(false)
	_player.set_process(false)
	_player.set("velocity", Vector3.ZERO)
	_player.global_position = Vector3(SPAWN_X, _pin_y, SPAWN_Z)
	_world.center = Vector2(SPAWN_X, SPAWN_Z)
	_world.recentre(true)


func _process(_d: float) -> bool:
	_f += 1
	if _f > 12000:
		print("S3_VERIFY timeout")
		quit(1)
		return true
	if _started:
		return false
	if _sc == null or not is_instance_valid(_sc):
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
	_world.set_process(false)
	_cache_mats()
	_freeze_time()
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


func _freeze_time() -> void:
	for m in _grass_mats:
		m.set_shader_parameter("time_override", 7.0)
	for m in _terrain_mats:
		m.set_shader_parameter("time", 7.0)


## 固定视角：只改姿态/高度，XZ 不动（草海中心无需重建）；同步 cam_pos 给距离雾/草影。
func _set_view(pitch: float, lift: float, heading: float) -> void:
	_player.global_position = Vector3(SPAWN_X, _pin_y + lift, SPAWN_Z)
	_player.rotation = Vector3(0.0, heading, 0.0)
	_player.set("_yaw", heading)
	_player.set("_pitch", pitch)
	var cam: Camera3D = _player.get_node("Camera3D")
	cam.position = Vector3(0.0, float(_player.get("eye_height")), 0.0)
	cam.rotation = Vector3(pitch, 0.0, 0.0)
	await _wait(12)
	var cp: Vector3 = cam.global_position
	for m in _terrain_mats:
		m.set_shader_parameter("cam_pos", cp)
	for m in _grass_mats:
		m.set_shader_parameter("cam_pos", cp)
	await _wait(4)


func _apply_theme(name: String) -> void:
	_freeze_time()
	_main.call("_apply_theme", name)
	await _wait(8)


func _grab(path: String = "") -> Image:
	await _wait(4)
	RenderingServer.force_draw()
	var img: Image = root.get_texture().get_image()
	if img != null and path != "":
		img.save_png(path)
	return img


func _add_canopy(size: float, drop: float, ahead: float) -> MeshInstance3D:
	var c := MeshInstance3D.new()
	var cm := BoxMesh.new()
	cm.size = Vector3(size, 0.3, size)
	c.mesh = cm
	var cmat := StandardMaterial3D.new()
	cmat.albedo_color = Color(0.08, 0.08, 0.08)
	c.material_override = cmat
	var fwd := Vector3(-sin(HEADING), 0.0, -cos(HEADING))
	var gy: float = _world.ground_height(SPAWN_X, SPAWN_Z)
	c.position = Vector3(SPAWN_X + fwd.x * ahead, gy + drop, SPAWN_Z + fwd.z * ahead)
	c.name = "S3VerifyCanopy"
	root.add_child(c)
	return c


## ROI 内「开遮挡 - 无遮挡」变暗像素的线性亮度比（逐通道线性色/基线线性色，取中位与均值）。
func _shadow_ratio(with_img: Image, off_img: Image, roi: Rect2i, thr: float) -> Dictionary:
	var sx: float = float(with_img.get_width()) / 1280.0
	var sy: float = float(with_img.get_height()) / 720.0
	var rr := Rect2i(int(round(roi.position.x * sx)), int(round(roi.position.y * sy)),
			maxi(2, int(round(roi.size.x * sx))), maxi(2, int(round(roi.size.y * sy))))
	var a: Image = with_img.get_region(rr)
	var b: Image = off_img.get_region(rr)
	a.convert(Image.FORMAT_RGB8)
	b.convert(Image.FORMAT_RGB8)
	var da: PackedByteArray = a.get_data()
	var db: PackedByteArray = b.get_data()
	var w: int = rr.size.x
	var h: int = rr.size.y
	var ar: Array[float] = []
	var ag: Array[float] = []
	var ab: Array[float] = []
	for y in range(h):
		for x in range(w):
			var o: int = (y * w + x) * 3
			var d: float = (float(db[o]) - float(da[o]) + float(db[o + 1]) - float(da[o + 1])
					+ float(db[o + 2]) - float(da[o + 2])) / 3.0
			if d <= thr:
				continue
			ar.append(_lin[da[o]] / maxf(_lin[db[o]], 1e-5))
			ag.append(_lin[da[o + 1]] / maxf(_lin[db[o + 1]], 1e-5))
			ab.append(_lin[da[o + 2]] / maxf(_lin[db[o + 2]], 1e-5))
	var n: int = ar.size()
	if n < 20:
		return {"n": n, "frac": float(n) / float(w * h), "med": Vector3.ZERO, "mean": Vector3.ZERO}
	ar.sort()
	ag.sort()
	ab.sort()
	var m: int = n / 2
	var sum_r := 0.0
	var sum_g := 0.0
	var sum_b := 0.0
	for i in range(n):
		sum_r += ar[i]
		sum_g += ag[i]
		sum_b += ab[i]
	return {
		"n": n, "frac": float(n) / float(w * h),
		"med": Vector3(ar[m], ag[m], ab[m]),
		"mean": Vector3(sum_r / float(n), sum_g / float(n), sum_b / float(n)),
	}


## 区域平均色（0..255 sRGB）。
func _grab_mean(img: Image, roi: Rect2i) -> Vector3:
	var sx: float = float(img.get_width()) / 1280.0
	var sy: float = float(img.get_height()) / 720.0
	var rr := Rect2i(int(round(roi.position.x * sx)), int(round(roi.position.y * sy)),
			maxi(2, int(round(roi.size.x * sx))), maxi(2, int(round(roi.size.y * sy))))
	var a: Image = img.get_region(rr)
	a.convert(Image.FORMAT_RGB8)
	var da: PackedByteArray = a.get_data()
	var w: int = rr.size.x
	var h: int = rr.size.y
	var sr := 0.0
	var sg := 0.0
	var sb := 0.0
	for i in range(w * h):
		sr += float(da[i * 3])
		sg += float(da[i * 3 + 1])
		sb += float(da[i * 3 + 2])
	var inv: float = 1.0 / float(w * h)
	return Vector3(sr * inv, sg * inv, sb * inv)


static func _lum(c: Vector3) -> float:
	return 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z


func _static_checks() -> void:
	var ts: String = _read("res://shaders/toon_terrain.gdshader")
	var tc: String = _read("res://shaders/toon_terrain_cpu.gdshader")
	var gw: String = _read("res://shaders/grass_wind.gdshader")
	var gs: String = _read("res://scripts/GrassScatter.gd")
	var tw: String = _read("res://scripts/TerrainWorld.gd")
	var sty: String = _read("res://scripts/ToonStyle.gd")
	var mg: String = _read("res://scripts/Main.gd")
	var scn: String = _read("res://Main.tscn")

	# ---- 1) 地形真方向光 + 双色打包 ----
	_check(ts.contains("render_mode cull_back, fog_disabled, depth_draw_opaque, ambient_light_disabled")
			and not ts.contains("render_mode unshaded")
			and tc.contains("ambient_light_disabled") and not tc.contains("render_mode unshaded"),
			"s3_terrain_lit", "地形 GPU/CPU 均去 unshaded、禁用引擎环境光，改 lit（昼夜/真阴影可驱动）")
	_check(ts.contains("cast_tint = mix(col * 0.64, palette_color(biome, 0) * 0.50, 0.24)")
			and tc.contains("cast_tint = mix(col * 0.64, palette_color(biome, 0) * 0.50, 0.24)")
			and ts.contains("col_cast = mix(col, cast_tint") and tc.contains("col_cast = mix(col, cast_tint"),
			"s3_cast_recipe", "真阴影暗部 cast_tint 与 S1 地面草影同一冷暗配方（col*0.64 混 0.24 调色板 shadow 色）")
	_check(ts.contains("ALBEDO = max(lin_lit - lin_sh, vec3(0.0))") and ts.contains("EMISSION = lin_sh")
			and tc.contains("ALBEDO = max(lin_lit - lin_sh, vec3(0.0))") and tc.contains("EMISSION = lin_sh")
			and ts.contains("lin_sh = min(lin_sh, lin_lit)"),
			"s3_two_color_pack", "双色打包：ALBEDO=亮部增量、EMISSION=暗部色；light() 按可见度混合，影内落到色板暗部")
	_check(ts.contains("void light()") and ts.contains("LIGHT_COLOR * vis / PI")
			and tc.contains("void light()") and tc.contains("LIGHT_COLOR * vis / PI"),
			"s3_terrain_light_fn", "地形自定义 light()：shadow map 可见度 × 太阳色/能量（/PI 与引擎 Lambert 同尺度）")

	# ---- 2) 草海 lit + 真阴影冷暗比例 ----
	_check(gw.contains("render_mode cull_disabled, depth_prepass_alpha, ambient_light_disabled")
			and gw.contains("uniform vec3 shadow_ratio = vec3(0.31, 0.30, 0.49)")
			and gw.contains("void light()") and gw.contains("sun * shadow_ratio")
			and not gw.contains("shadow_fill") and not gw.contains("unshaded"),
			"s3_grass_lit", "草海改 lit：禁环境光固定填充，light() 影内换成 sun*shadow_ratio（乘太阳色/能量）")
	_check(gw.contains("vec3 lit =") == false and gw.contains("DIFFUSE_LIGHT += mix(sun * shadow_ratio, sun * ndl, vis)")
			and gw.contains("clamp(dot(NORMAL, LIGHT) * 0.70 + 0.30"),
			"s3_grass_light_fn", "草 light()：半包裹 Lambert 直射 + 阴影可见度混合；影内/背光都不发死黑")
	_check(gw.contains("mix(vec3(1.0), vec3(0.90, 0.94, 1.09), scool)"),
			"s3_self_shadow_cool", "S1 草自身丛影冷偏 (0.90,0.94,1.09)，最深线性色与真阴影实测同族")

	# ---- 3) 参数集中 + 注入 ----
	_check(sty.contains("\"cast_shadow_strength\": 0.78")
			and sty.contains("\"grass_shadow_strength\": 0.78")
			and sty.contains("\"grass_self_shadow_strength\": 0.28")
			and sty.contains("\"grass_shadow_ratio_r\": 0.31")
			and sty.contains("\"grass_shadow_ratio_g\": 0.30")
			and sty.contains("\"grass_shadow_ratio_b\": 0.49"),
			"s3_style_params", "ToonStyle 单点参数：cast/ground 同 0.78；self 0.28 + shadow_ratio(0.31,0.30,0.49)")
	_check(tw.contains("cast_shadow_strength") and tw.contains("palette_color(_theme, 1, 1) * 0.72")
			and gs.contains("set_shader_parameter(\"shadow_ratio\"") and gs.contains("grass_shadow_ratio_r")
			and not gs.contains("SHADOW_CASTING_SETTING_ON"),
			"s3_inject", "TerrainWorld 注入 cast_shadow_strength；GrassScatter 注入 shadow_ratio；草海材质不投影")

	# ---- 4) 方向光朝向修复 + 场景阴影参数 + 投影者 ----
	_check(mg.contains("sun.look_at(sun.global_position - d, Vector3.UP)")
			and not mg.contains("sun.look_at(sun.global_position + d"),
			"s3_sun_dir_fix", "Main.gd 太阳灯 look_at(-d)：光线从太阳射向地面（修掉方向反向导致光从地下照）")
	_check(scn.contains("shadow_enabled = true") and scn.contains("directional_shadow_max_distance = 160.0")
			and scn.contains("directional_shadow_mode = 1") and scn.contains("shadow_normal_bias = 1.2"),
			"s3_sun_shadow_cfg", "Main.tscn Sun 开 4 split 方向光阴影，max_distance=160m、normal_bias=1.2")
	_check(tw.contains("SHADOW_CASTING_SETTING_ON if kind != \"grass\"")
			and tw.contains("_sea_plane.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF")
			and tw.contains("_near_water.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF")
			and tw.contains("wnode.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF"),
			"s3_casters", "树/石投射真阴影；稀疏草、海面、近景水面、湖面不投射（避免大平面自遮挡）")

	# ---- 5) 远景统一：草地层按适生铺开 ----
	_check(ts.contains("float g_suit = grass_mask * g_slope * g_high * g_low")
			and ts.contains("float g_pres_suit = smoothstep(0.02, 0.42, g_suit)")
			and ts.contains("clamp(g_pres_suit * grass_ground_strength * g_band")
			and tc.contains("float g_pres_suit = smoothstep(0.02, 0.42, g_suit)")
			and tc.contains("clamp(g_pres_suit * grass_ground_strength * g_band"),
			"s3_far_ground_unify", "L3 草地层按适生（群系/坡度/海拔）铺开，不被 85m 覆盖阈值切出硬边跳回基础群系色")

	# ---- 6) 色调解析：S1 自身丛影 vs 地形真阴影 ----
	var self_s := 1.0 - float(ToonStyle.SHADER_PARAMS.get("grass_self_shadow_strength", 0.28))
	var self_lin := Vector3(
			pow(self_s * 0.90, 2.2), pow(self_s * 0.94, 2.2), pow(self_s * 1.09, 2.2))
	var col: Color = ToonStyle.palette_color("day", 1, 1)
	var pal_sh: Color = ToonStyle.palette_color("day", 1, 0)
	var c := Vector3(col.r, col.g, col.b)
	var ps := Vector3(pal_sh.r, pal_sh.g, pal_sh.b)
	var cast_tint: Vector3 = c * 0.64 * 0.76 + ps * 0.50 * 0.24
	var col_cast: Vector3 = c * 0.22 + cast_tint * 0.78
	var cast_lin := Vector3(pow(col_cast.x / c.x, 2.2), pow(col_cast.y / c.y, 2.2), pow(col_cast.z / c.z, 2.2))
	var max_diff: float = maxf(maxf(absf(self_lin.x - cast_lin.x), absf(self_lin.y - cast_lin.y)),
			absf(self_lin.z - cast_lin.z))
	_check(max_diff <= 0.08, "s3_tone_self_vs_cast",
			"S1 自身丛影最深线性色 (%s) ≈ 地形真阴影 (%s)，最大通道差 %.3f ≤ 0.08" % [
				str(_v3(self_lin)), str(_v3(cast_lin)), max_diff])
	_check(sty.contains("\"grass_shadow_strength\": 0.78") and sty.contains("\"cast_shadow_strength\": 0.78")
			and ts.contains("sh_tint = mix(col * 0.64, sh_col * 0.50, 0.24)"),
			"s3_tone_ground_vs_cast", "S1 地面草影与地形真阴影共用 sh_tint 配方且强度同为 0.78（满密度同深度同色相）")


func _v3(v: Vector3) -> String:
	return "(%.3f, %.3f, %.3f)" % [v.x, v.y, v.z]


func _run() -> void:
	_static_checks()

	# ============ 1) 昼夜光照变化（平视草地） ============
	await _set_view(-0.10, 0.0, HEADING)
	var eye_imgs: Dictionary = {}
	for t: String in ["day", "dusk", "night"]:
		await _apply_theme(t)
		eye_imgs[t] = await _grab(OUT + "/eye_%s.png" % t)
	var eb: Rect2i = Rect2i(0, 518, 1280, 166)
	var e_day: Vector3 = _grab_mean(eye_imgs["day"], eb)
	var e_dusk: Vector3 = _grab_mean(eye_imgs["dusk"], eb)
	var e_night: Vector3 = _grab_mean(eye_imgs["night"], eb)
	var l_day: float = _lum(e_day)
	var l_dusk: float = _lum(e_dusk)
	var l_night: float = _lum(e_night)
	_check(l_day > l_dusk + 12.0 and l_dusk > l_night + 6.0 and l_night < l_day * 0.72,
			"daynight_brightness", "草地随光照变亮变暗：day 亮度 %.1f > dusk %.1f > night %.1f（night/day=%.2f）" % [
				l_day, l_dusk, l_night, l_night / l_day])
	_check(e_dusk.x / e_dusk.z > (e_day.x / e_day.z) * 1.5,
			"daynight_dusk_warm", "黄昏草地受暖阳染色：R/B=%.2f（白天 %.2f）" % [
				e_dusk.x / e_dusk.z, e_day.x / e_day.z])
	_check(e_night.z / e_night.x > (e_day.z / e_day.x) * 2.0,
			"daynight_night_moon", "夜晚草地受月光冷蓝染色：B/R=%.2f（白天 %.2f）" % [
				e_night.z / e_night.x, e_day.z / e_day.x])

	# ============ 2) 远景俯视三时段：L2 密草区 vs L3 草地层色调统一 ============
	await _set_view(-0.85, 55.0, HEADING)
	var sky_imgs: Dictionary = {}
	for t: String in ["day", "dusk", "night"]:
		await _apply_theme(t)
		sky_imgs[t] = await _grab(OUT + "/sky_%s.png" % t)
	var dense_roi: Rect2i = Rect2i(500, 450, 200, 100)
	var outer_roi: Rect2i = Rect2i(50, 200, 150, 60)
	for t2: String in ["day", "dusk", "night"]:
		var dense: Vector3 = _grab_mean(sky_imgs[t2], dense_roi)
		var outer: Vector3 = _grab_mean(sky_imgs[t2], outer_roi)
		var d_gr: float = absf(dense.y / dense.x - outer.y / outer.x)
		var d_bg: float = absf(dense.z / dense.y - outer.z / outer.y)
		var lr: float = _lum(dense) / maxf(_lum(outer), 1.0)
		_check(d_gr < 0.12 and d_bg < 0.12 and lr > 0.60 and lr < 1.05,
				"far_tone_%s" % t2,
				"远景 %s：密草区 vs 外侧草地层 Δ(G/R)=%.3f Δ(B/G)=%.3f 亮度比=%.2f（同色系、过渡自然）" % [
					t2, d_gr, d_bg, lr])
		if t2 == "day":
			var o_day: Vector3 = outer
			_check(o_day.y / o_day.x < 1.25 and o_day.z / o_day.y < 0.58,
					"far_ground_not_forest",
					"白天外侧地面为草色（G/R=%.2f<1.25, B/G=%.2f<0.58），不再跳回深绿森林基础群系色" % [
						o_day.y / o_day.x, o_day.z / o_day.y])

	# ============ 3) 真阴影落在地形 L3 层 ============
	await _apply_theme("day")
	await _set_view(-0.85, 55.0, HEADING)
	var ter_off: Image = await _grab(OUT + "/canopy_terrain_off.png")
	var canopy_t: MeshInstance3D = _add_canopy(26.0, 26.0, 125.0)
	await _wait(3)
	var ter_on: Image = await _grab(OUT + "/canopy_terrain_on.png")
	canopy_t.queue_free()
	await _wait(2)
	var r_t: Dictionary = _shadow_ratio(ter_on, ter_off, Rect2i(540, 175, 80, 55), 16.0)
	var tmed: Vector3 = r_t["med"] if r_t.has("med") else Vector3.ZERO
	var t_good: bool = int(r_t["n"]) >= 200 and tmed.x < 0.65 and tmed.x > 0.15 and tmed.z / maxf(tmed.x, 0.001) > 1.2
	_check(t_good, "terrain_real_shadow",
			"地形真阴影可见：遮挡板下 %d 像素线性压暗比中位 %s，B/R=%.2f（冷蓝暗部，亮度降到 %.0f%%）" % [
				int(r_t["n"]), _v3(tmed), tmed.z / maxf(tmed.x, 0.001), tmed.x * 100.0])

	# ============ 4) 真阴影落在草海 + 与 S1 草影/地面影色调对齐 ============
	await _set_view(-0.75, 16.0, HEADING)
	var gr_off: Image = await _grab(OUT + "/canopy_grass_off.png")
	var canopy_g: MeshInstance3D = _add_canopy(12.0, 10.0, 28.0)
	await _wait(3)
	var gr_on: Image = await _grab(OUT + "/canopy_grass_on.png")
	canopy_g.queue_free()
	await _wait(2)
	var r_g: Dictionary = _shadow_ratio(gr_on, gr_off, Rect2i(360, 250, 400, 220), 20.0)
	var gmed: Vector3 = r_g["med"] if r_g.has("med") else Vector3.ZERO
	_check(int(r_g["n"]) >= 1500 and gmed.x > 0.20 and gmed.x < 0.60 and gmed.z / maxf(gmed.x, 0.001) > 1.15,
			"grass_real_shadow",
			"草海真阴影可见：影内 %d 像素线性比中位 %s（亮度降到 %.0f%%，B/R=%.2f）" % [
				int(r_g["n"]), _v3(gmed), gmed.x * 100.0, gmed.z / maxf(gmed.x, 0.001)])
	var diffs: Vector3 = Vector3(absf(gmed.x - tmed.x), absf(gmed.y - tmed.y), absf(gmed.z - tmed.z))
	var dmax: float = maxf(diffs.x, maxf(diffs.y, diffs.z))
	_check(dmax <= 0.06, "shadow_tone_terrain_vs_grass",
			"草海真阴影 vs 地形真阴影线性色一致：草 %s / 地形 %s，最大通道差 %.3f ≤ 0.06" % [
				_v3(gmed), _v3(tmed), dmax])
	# S1 自身丛影解析最深色与实测真阴影比较
	var self_s2 := 1.0 - float(ToonStyle.SHADER_PARAMS.get("grass_self_shadow_strength", 0.28))
	var self_lin2 := Vector3(pow(self_s2 * 0.90, 2.2), pow(self_s2 * 0.94, 2.2), pow(self_s2 * 1.09, 2.2))
	var d_self: Vector3 = Vector3(absf(self_lin2.x - tmed.x), absf(self_lin2.y - tmed.y), absf(self_lin2.z - tmed.z))
	var d_self_max: float = maxf(d_self.x, maxf(d_self.y, d_self.z))
	_check(d_self_max <= 0.06, "shadow_tone_s1_self_vs_real",
			"S1 自身丛影最深色 %s vs 实测真阴影 %s，最大通道差 %.3f ≤ 0.06" % [
				_v3(self_lin2), _v3(tmed), d_self_max])

	_write_report()
	quit(0 if _fails == 0 else 1)


func _write_report() -> void:
	var fp: FileAccess = FileAccess.open(REPORT, FileAccess.WRITE)
	if fp != null:
		fp.store_string("S3 验收：真方向光阴影 + 风格化草影/地面草影色调对齐 + 远景统一\n\n")
		for ln in _lines:
			fp.store_string(ln + "\n")
		fp.store_string("\n总判定: " + ("通过" if _fails == 0 else "失败") + "\n")
		fp.close()
	print("S3_VERIFY n=%d fail=%d" % [_lines.size(), _fails])
