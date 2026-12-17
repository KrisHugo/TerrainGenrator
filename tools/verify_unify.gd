extends SceneTree
## 统一渲染/运动修复验收：静态契约 + 运行时材质同步 + 树石近景留存 + 陡坡行走 +
## 飞行防穿地 + 高速移动刷新 + 云影像素对比。真实窗口渲染。
## 用法：Godot --path . --resolution 1280x720 --script res://tools/verify_unify.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/unify"
const SPAWN := Vector2(-94000.0, 170800.0)
const STEEP := Vector2(-91300.0, 174700.0)
const LIT_SHADERS := [
	"res://shaders/toon_terrain.gdshader",
	"res://shaders/toon_terrain_cpu.gdshader",
	"res://shaders/toon_water.gdshader",
	"res://shaders/grass_wind.gdshader",
	"res://shaders/toon_grass_field.gdshader",
	"res://shaders/toon_decor.gdshader",
]

var _main: Node
var _world
var _player
var _scatter
var _fails: int = 0
var _passes: int = 0
var _lines: Array = []
var _phase: int = 0
var _t: float = 0.0
var _frames: int = 0
var _tree_pos: Vector2 = Vector2.ZERO
var _start_pos: Vector3 = Vector3.ZERO
var _min_clear: float = 1e9
var _move_origin: Vector2 = Vector2.ZERO
var _travel: float = 0.0
var _min_decor: int = 99999
var _center0: Vector2 = Vector2.ZERO
var _ring_center0: Vector2 = Vector2.ZERO
var _img_off: Image
var _pending_after: bool = false


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")


func _check(ok: bool, name: String, detail: String = "") -> void:
	if ok:
		_passes += 1
		print("PASS ", name, " ", detail)
		_lines.append("PASS %s %s" % [name, detail])
	else:
		_fails += 1
		print("FAIL ", name, " ", detail)
		_lines.append("FAIL %s %s" % [name, detail])


func _get_scatter():
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	return _scatter


func _settled() -> bool:
	if is_nan(_world._center_committed.x) or not (_world._pending_data as Dictionary).is_empty():
		return false
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	if bool(_world._decor_busy) or (_world._decor_lists as Dictionary).is_empty():
		return false
	var sc = _get_scatter()
	if sc == null:
		return false
	var st: Dictionary = sc.stats()
	if bool(st.get("busy", true)) or int(st.get("total", 0)) <= 0:
		return false
	if not bool(st.get("gpu_ready", false)):
		return false
	return int(st.get("gpu_ring_missing", 99)) == 0 and int(st.get("gpu_dense_pending", 99)) == 0


func _surface(x: float, z: float) -> float:
	var h: float = _world.ring_height_at(x, z)
	if is_nan(h) or is_inf(h):
		h = _world.ground_height(x, z)
	return maxf(h, _world.sea)


func _teleport(xz: Vector2, lift: float, yaw_deg: float, pitch_deg: float, flying: bool = true) -> void:
	_player.set("flying", flying)
	_player.set("velocity", Vector3.ZERO)
	_player.global_position = Vector3(xz.x, _surface(xz.x, xz.y) + lift, xz.y)
	_player.set("_yaw", deg_to_rad(yaw_deg))
	_player.set("_pitch", deg_to_rad(pitch_deg))
	_world.center = xz
	_world.recentre()


func _static_checks() -> void:
	for path: String in LIT_SHADERS:
		var f: FileAccess = FileAccess.open(path, FileAccess.READ)
		var src: String = f.get_as_text() if f != null else ""
		if f != null: f.close()
		_check(src.contains("toon_common.gdshaderinc"), "shader_common_" + path.get_file(), "")
		_check(src.contains("toon_cloud_shadow") and src.contains("TOON_LIGHT_GAIN"), "shader_unified_light_" + path.get_file(), "")
		_check(src.contains("toon_pack_colors") and src.contains("smoothstep(fog_near, fog_far"), "shader_unified_fog_" + path.get_file(), "")
		var rm_start: int = src.find("render_mode")
		var rm_end: int = src.find(";", rm_start) if rm_start >= 0 else -1
		var rm: String = src.substr(rm_start, rm_end - rm_start) if rm_end > rm_start else ""
		_check(not rm.contains("unshaded") and rm.contains("ambient_light_disabled"), "shader_lit_" + path.get_file(), rm.strip_edges())
	var f_sky: FileAccess = FileAccess.open("res://shaders/toon_sky.gdshader", FileAccess.READ)
	var sky_src: String = f_sky.get_as_text() if f_sky != null else ""
	if f_sky != null: f_sky.close()
	_check(sky_src.contains("toon_common.gdshaderinc") and sky_src.contains("toon_cloud_density_at"), "sky_cloud_shared_with_shadow", "")
	var f_grass: FileAccess = FileAccess.open("res://shaders/grass_wind.gdshader", FileAccess.READ)
	var g_src: String = f_grass.get_as_text() if f_grass != null else ""
	if f_grass != null: f_grass.close()
	_check(g_src.contains("toon_bend_rotate") and not g_src.contains("VERTEX += (vec4(wind_world"), "grass_wind_length_preserving_bend", "")
	var f_t: FileAccess = FileAccess.open("res://shaders/toon_terrain.gdshader", FileAccess.READ)
	var t_src: String = f_t.get_as_text() if f_t != null else ""
	if f_t != null: f_t.close()
	_check(t_src.contains("toon_grass_col") and g_src.contains("toon_grass_col"), "grass_color_field_shared_L3_sea", "")
	var f_c: FileAccess = FileAccess.open("res://scripts/FirstPersonController.gd", FileAccess.READ)
	var c_src: String = f_c.get_as_text() if f_c != null else ""
	if f_c != null: f_c.close()
	_check(not c_src.contains("move_and_slide(") and c_src.contains("fly_clearance") and c_src.contains("_surface_at"), "controller_heightfield_and_fly_clamp", "")
	# 静态档 fog 与天空地平线一致
	for nm: String in ["day", "dusk", "night"]:
		var a: Vector2 = SkyLookModel.anchors_for_theme(nm)
		var b: Dictionary = SkyLookModel.sample(a.x, a.y)
		var tf: Color = ToonStyle.THEMES[nm]["fog"]
		var bf: Color = b["fog"]
		var df: float = maxf(absf(tf.r - bf.r), maxf(absf(tf.g - bf.g), absf(tf.b - bf.b)))
		_check(df < 0.02, "fog_matches_sky_horizon_" + nm, "diff=%.3f" % df)


func _mats() -> Array:
	var out: Array = []
	for r in _world._rings:
		for k in ["displace_mat", "cpu_mat"]:
			var m: ShaderMaterial = r.get(k) as ShaderMaterial
			if m != null: out.append(m)
	out.append(_world._water_near_mat)
	out.append(_world._water_far_mat)
	out.append(_world._grass_field_mat)
	for kind in _world._decor_mats:
		out.append(_world._decor_mats[kind])
	var sc = _get_scatter()
	if sc != null:
		out.append_array(sc.get("_mats"))
	return out


func _check_sync(theme_name: String) -> void:
	var a: Vector2 = SkyLookModel.anchors_for_theme(theme_name)
	var b: Dictionary = SkyLookModel.sample(a.x, a.y)
	var ld: Vector3 = b["sun_dir"]
	var fog: Color = b["fog"]
	var mats: Array = _mats()
	var bad_dir: int = 0
	var bad_fog: int = 0
	var bad_cs: int = 0
	var checked: int = 0
	for m in mats:
		if m == _world._grass_field_mat and _world._grass_field_chunks.is_empty():
			continue
		var sm: ShaderMaterial = m as ShaderMaterial
		if sm == null:
			continue
		checked += 1
		var sd_v: Variant = sm.get_shader_parameter("sun_dir")
		if sd_v != null:
			var sd: Vector3 = sd_v as Vector3
			if sd.normalized().dot(ld.normalized()) < 0.999:
				bad_dir += 1
		var fc_v: Variant = sm.get_shader_parameter("fog_color")
		if fc_v != null:
			var fc: Color = Color(fc_v) if fc_v is Color else Color(Vector3(fc_v).x, Vector3(fc_v).y, Vector3(fc_v).z)
			if maxf(absf(fc.r - fog.r), maxf(absf(fc.g - fog.g), absf(fc.b - fog.b))) > 0.02:
				bad_fog += 1
		var cs_v: Variant = sm.get_shader_parameter("cloud_shadow_strength")
		if cs_v != null and float(cs_v) < 0.4:
			bad_cs += 1
	_check(checked >= 4 and bad_dir == 0, "sync_sun_dir_" + theme_name, "mats=%d bad=%d" % [checked, bad_dir])
	_check(bad_fog == 0, "sync_fog_color_" + theme_name, "bad=%d" % bad_fog)
	_check(bad_cs == 0, "sync_cloud_shadow_" + theme_name, "bad=%d" % bad_cs)
	# 引擎 Sun 灯与 bundle 同源
	var sun: DirectionalLight3D = _main.get_node("Sun")
	var emit_dir: Vector3 = -sun.global_transform.basis.z
	_check(emit_dir.normalized().dot((-ld).normalized()) > 0.999, "sun_light_direction_" + theme_name,
			"dot=%.4f" % emit_dir.normalized().dot((-ld).normalized()))


func _find_tree_near(around: Vector2, dmin: float) -> Vector2:
	var buf: PackedFloat32Array = (_world._decor_lists as Dictionary).get("tree", PackedFloat32Array()) as PackedFloat32Array
	var best := Vector2.ZERO
	var best_d := 1e12
	for k in range(buf.size() / 16):
		var o: int = k * 16
		var p := Vector2(buf[o + 9], buf[o + 11])
		var d: float = p.distance_to(around)
		if d >= dmin and d < best_d:
			best_d = d
			best = p
	return best


func _contains_world_pos(kind: String, p: Vector2, tol: float) -> bool:
	var buf: PackedFloat32Array = (_world._decor_lists as Dictionary).get(kind, PackedFloat32Array()) as PackedFloat32Array
	for k in range(buf.size() / 16):
		var o: int = k * 16
		if Vector2(buf[o + 9], buf[o + 11]).distance_to(p) <= tol:
			return true
	return false


func _capture(name: String) -> Image:
	var img: Image = root.get_viewport().get_texture().get_image()
	if img != null:
		img.save_png(OUT + "/" + name + ".png")
	return img


func _process(delta: float) -> bool:
	_frames += 1
	_t += delta
	if _frames > 12000:
		_check(false, "timeout", "phase=%d" % _phase)
		_finish()
		return true
	match _phase:
		0:
			if _settled():
				_static_checks()
				_check_sync("day")
				_main.call("_apply_theme", "night")
				_check_sync("night")
				_main.call("_apply_theme", "dusk")
				_check_sync("dusk")
				_main.call("_apply_theme", "day")
				# 树石近景留存测试：选一棵树，站到 8.6m 近处并强制换中心重排
				# 选一棵距其吸附中心（切比雪夫）最近的树：站到该中心即可让树落入旧 13m 留空区。
				var tbuf: PackedFloat32Array = (_world._decor_lists as Dictionary).get("tree", PackedFloat32Array()) as PackedFloat32Array
				var best_tree := Vector2.ZERO
				var best_cheb := 1e9
				for k in range(tbuf.size() / 16):
					var o: int = k * 16
					var tp := Vector2(tbuf[o + 9], tbuf[o + 11])
					if tp.distance_to(SPAWN) > 400.0:
						continue
					var scn: Vector2 = _world.snapped_center(tp, _world.center_snap)
					var cheb: float = maxf(absf(tp.x - scn.x), absf(tp.y - scn.y))
					if cheb < best_cheb:
						best_cheb = cheb
						best_tree = tp
				_tree_pos = best_tree
				_check(_tree_pos != Vector2.ZERO and best_cheb < 12.0, "tree_found_near_spawn",
						"%s cheb=%.1f" % [str(_tree_pos), best_cheb])
				var sc = _get_scatter()
				var rings: Array = sc.get("_gpu_rings")
				_check(rings.size() == 3 and (rings[0]["node"] as MultiMeshInstance3D).cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
						and (rings[1]["node"] as MultiMeshInstance3D).cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_ON
						and (rings[2]["node"] as MultiMeshInstance3D).cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_ON,
						"grass_shadow_cast_tiers", "L0=off L1/L2=on")
				# 站到该树的吸附中心：重排后树仍应在 13m 留空区之内且存在
				var tcenter: Vector2 = _world.snapped_center(_tree_pos, _world.center_snap)
				_teleport(tcenter, 1.8, 0.0, 0.0)
				var dx: float = _tree_pos.x - tcenter.x
				var dz: float = _tree_pos.y - tcenter.y
				_player.set("_yaw", atan2(-dx, -dz))
				_player.set("_pitch", deg_to_rad(0.0))
				_phase = 1; _t = 0.0
		1:
			if _t > 0.6 and _settled():
				var dist_c: float = _tree_pos.distance_to(_world._center_committed)
				var present: bool = _contains_world_pos("tree", _tree_pos, 0.05)
				var active_n: int = (_world._decor_mms["tree"] as MultiMesh).visible_instance_count
				var inside_box: bool = maxf(absf(_tree_pos.x - _world._center_committed.x), absf(_tree_pos.y - _world._center_committed.y)) < 13.0
				_check(present and inside_box and active_n > 0, "tree_visible_when_close",
						"cheb_to_center=%.1f present=%s active=%d" % [maxf(absf(_tree_pos.x - _world._center_committed.x), absf(_tree_pos.y - _world._center_committed.y)), str(present), active_n])
				_capture("verify_tree_close")
				# 陡坡行走
				_player.set("flying", false)
				_player.set("velocity", Vector3.ZERO)
				_player.global_position = Vector3(STEEP.x, _surface(STEEP.x, STEEP.y) + 0.1, STEEP.y)
				var hc: float = _surface(STEEP.x, STEEP.y)
				var g := Vector2(_surface(STEEP.x + 6.0, STEEP.y) - hc, _surface(STEEP.x, STEEP.y + 6.0) - hc)
				_player.set("_yaw", atan2(-g.x, -g.y))
				_world.center = STEEP
				_world.recentre(true)
				_phase = 2; _t = 0.0
		2:
			if _t > 0.5 and _settled():
				_start_pos = _player.global_position
				Input.action_press("move_forward")
				_phase = 3; _t = 0.0
		3:
			if _t >= 1.5:
				Input.action_release("move_forward")
				var p: Vector3 = _player.global_position
				var moved: float = Vector2(p.x - _start_pos.x, p.z - _start_pos.y * 0.0 - _start_pos.z).length()
				moved = Vector2(p.x - _start_pos.x, p.z - _start_pos.z).length()
				var dy: float = p.y - _surface(p.x, p.z)
				_check(moved > 8.0 and absf(dy) < 0.25 and bool(_player.get("_grounded")), "slope_walk_not_stuck",
						"moved=%.1fm dy=%.2f grounded=%s slope=%.0f" % [moved, dy, str(_player.get("_grounded")), float(_player.get("_slope_deg"))])
				# 飞行防穿地
				_player.set("flying", true)
				var p0: Vector3 = _player.global_position
				_player.global_position = Vector3(p0.x, _surface(p0.x, p0.z) + 8.0, p0.z)
				_player.set("_pitch", deg_to_rad(-55.0))
				Input.action_press("move_forward")
				Input.action_press("sprint")
				_min_clear = 1e9
				_phase = 4; _t = 0.0
		4:
			if _t > 0.01:
				var p2: Vector3 = _player.global_position
				_min_clear = minf(_min_clear, p2.y - _surface(p2.x, p2.z))
			if _t >= 1.2:
				Input.action_release("move_forward")
				Input.action_release("sprint")
				_check(_min_clear >= 0.5, "fly_no_ground_clip", "min_clear=%.2f" % _min_clear)
				# 高速移动刷新：沿固定方向 42m/s 两秒
				_player.set("flying", true)
				_player.set("velocity", Vector3.ZERO)
				_teleport(SPAWN, 40.0, 41.0, -10.0)
				_phase = 5; _t = 0.0
		5:
			if _t > 0.5 and _settled():
				_center0 = Vector2(_world._center_committed)
				_ring_center0 = Vector2(_world._rings[0]["center"])
				_move_origin = SPAWN
				_travel = 0.0
				_min_decor = 99999
				Input.action_release("move_forward")
				_phase = 6; _t = 0.0
		6:
			# 直接按 42m/s 推进并驱动 world.recentre，测高速度下地形/草/装饰自动刷新
			var step_s: float = clampf(delta, 0.0, 0.05)
			_travel += 42.0 * step_s
			var heading: float = 0.4014257
			var px: float = _move_origin.x + sin(heading) * _travel
			var pz: float = _move_origin.y + cos(heading) * _travel
			_player.set("flying", true)
			_player.set("velocity", Vector3.ZERO)
			_player.global_position = Vector3(px, _surface(px, pz) + 40.0, pz)
			_world.center = Vector2(px, pz)
			_world.recentre()
			var sc = _get_scatter()
			if sc != null:
				var st: Dictionary = sc.stats()
				if bool(st.get("gpu_ready", false)):
					var act_n: int = (_world._decor_mms["tree"] as MultiMesh).visible_instance_count
					_min_decor = mini(_min_decor, act_n)
			if _t >= 2.0:
				_phase = 7; _t = 0.0
		7:
			if _t > 0.8 and _settled():
				var committed_moved: float = Vector2(_world._center_committed).distance_to(_center0)
				var ring0_moved: float = Vector2(_world._rings[0]["center"]).distance_to(_ring_center0)
				var sc = _get_scatter()
				var foot := Vector2i(floori(_player.global_position.x / 8.0), floori(_player.global_position.z / 8.0))
				var foot_ready: float = float(sc.call("ready_ratio", foot))
				var st2: Dictionary = sc.stats()
				_check(committed_moved > 50.0 and ring0_moved > 50.0, "fast_move_world_batch_refresh",
						"committed=%.1fm ring0=%.1fm" % [committed_moved, ring0_moved])
				_check(_min_decor > 0 and (_world._decor_mms["tree"] as MultiMesh).visible_instance_count > 0, "fast_move_decor_never_vanishes",
						"min_active=%d" % _min_decor)
				_check(foot_ready >= 0.999 and int(st2.get("gpu_ring_missing", 99)) == 0, "fast_move_grass_ready",
						"foot_ready=%.2f missing=%d" % [foot_ready, int(st2.get("gpu_ring_missing", 99))])
				# 云影冻结像素对比
				_teleport(SPAWN, 300.0, 41.0, -58.0)
				_phase = 8; _t = 0.0
		8:
			if _t > 0.6 and _settled():
				_phase = 9; _t = 0.0
		9:
			if _t > 0.3:
				# 暂停所有自动更新，固定时间 T=10（该时刻出生点上空有云团）
				_main.set_process(false)
				_world.set_process(false)
				var sc = _get_scatter()
				sc.set_process(false)
				_player.set_physics_process(false)
				var mats: Array = _mats()
				var sky_mat: ShaderMaterial = _main.get("_sky_mat")
				for m in mats:
					var sm: ShaderMaterial = m as ShaderMaterial
					if sm != null:
						sm.set_shader_parameter("time", 10.0)
						sm.set_shader_parameter("cloud_shadow_strength", 0.0)
				if sky_mat != null:
					sky_mat.set_shader_parameter("time", 10.0)
				_phase = 10; _t = 0.0
		10:
			if _t > 0.15:
				_img_off = _capture("verify_cloud_off").duplicate()
				var sc = _get_scatter()
				for m in _mats():
					var sm: ShaderMaterial = m as ShaderMaterial
					if sm != null:
						sm.set_shader_parameter("cloud_shadow_strength", 0.72)
				_phase = 11; _t = 0.0
		11:
			if _t > 0.15:
				var img_on: Image = _capture("verify_cloud_on")
				var w: int = mini(img_on.get_width(), _img_off.get_width())
				var h: int = mini(img_on.get_height(), _img_off.get_height())
				var n: int = 0
				var dark_n: int = 0
				var sum_dark: float = 0.0
				for y in range(0, h, 4):
					for x in range(0, w, 4):
						var a: Color = _img_off.get_pixel(x, y)
						var b: Color = img_on.get_pixel(x, y)
						var da: float = (a.r + a.g + a.b) / 3.0
						var db: float = (b.r + b.g + b.b) / 3.0
						n += 1
						if da - db > 0.015:
							dark_n += 1
						sum_dark += maxf(da - db, 0.0)
				var frac: float = float(dark_n) / float(maxi(n, 1))
				var mean_d: float = sum_dark / float(maxi(n, 1))
				_check(frac > 0.12 and mean_d > 0.008, "cloud_shadow_darkens_ground",
						"dark_frac=%.2f mean_delta=%.3f" % [frac, mean_d])
				_finish()
				return true
	return false


func _finish() -> void:
	var report: String = "UNIFY_VERIFY pass=%d fail=%d\n" % [_passes, _fails] + "\n".join(_lines) + "\n"
	var f: FileAccess = FileAccess.open(OUT + "/unify_report.txt", FileAccess.WRITE)
	if f != null:
		f.store_string(report)
		f.close()
	print("UNIFY_VERIFY pass=", _passes, " fail=", _fails)
	quit(0 if _fails == 0 else 1)
