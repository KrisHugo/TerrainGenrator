extends SceneTree
## 本轮海岸/沙滩/草影/草光照规则验收（静态契约 + 纯函数扫描）：
##  1) 三档静态主题 sun_dir 必须等于 SkyLookModel 同锚点的真实 light_dir（草/地形/装饰/灯同源）；
##  2) 海岸排除契约：CoverageField / grass_traits_at / 稀疏装饰 / 草场 / 地形草地层 / S1 地面草影
##     都以 beach_height(fade) 停草；海面以下与沙滩不长草、不落草影；
##  3) 沙滩带 + 水面泡沫/雾色：地形两路径有海滩沙色 band；toon_water fog 线性化（与地形同雾色）；
##  4) 水下/水面：湿顶点以海平面封顶再下沉（ocean=true 但 h>0 不再露出成"海里凸起"），
##     远海面下沉 > 近景波幅，近景间隙 > SEA_DROP + 远海下沉；
##  5) 草光照：SSS/rim 移入 light()、世界 sun_dir 经 VIEW_MATRIX 转视图空间、随阴影可见度衰减。
## 用法：Godot --path . --headless --script res://tools/verify_coast_rules.gd

const ROOT := "E:/GodotProjects/TerrainGenrator"
const SEED: int = 1
var _fails: int = 0
var _n: int = 0


func _read(path: String) -> String:
	return FileAccess.get_file_as_string(path)


func _check(ok: bool, name: String, detail: String) -> void:
	_n += 1
	print(("PASS " if ok else "FAIL "), name, " : ", detail)
	if not ok:
		_fails += 1


func _initialize() -> void:
	_static_checks()
	_light_dir_checks()
	_coverage_checks()
	print("COAST_RULES n=%d fail=%d" % [_n, _fails])
	quit(1 if _fails > 0 else 0)


func _static_checks() -> void:
	var sp: Dictionary = ToonStyle.SHADER_PARAMS
	_check(sp.has("beach_height") and absf(float(sp["beach_height"]) - 4.0) < 1e-4
			and sp.has("beach_fade") and absf(float(sp["beach_fade"]) - 1.8) < 1e-4,
			"beach_style_params", "beach_height=%.2f beach_fade=%.2f" % [
				float(sp.get("beach_height", -1.0)), float(sp.get("beach_fade", -1.0))])

	var ts: String = _read(ROOT + "/shaders/toon_terrain.gdshader")
	var tc: String = _read(ROOT + "/shaders/toon_terrain_cpu.gdshader")
	var tw: String = _read(ROOT + "/shaders/toon_water.gdshader")
	var gw: String = _read(ROOT + "/shaders/grass_wind.gdshader")
	var cf: String = _read(ROOT + "/scripts/CoverageField.gd")
	var world: String = _read(ROOT + "/scripts/TerrainWorld.gd")

	# 沙滩带 + 湿沙
	_check(ts.contains("uniform float beach_height = 4.0") and tc.contains("uniform float beach_height = 4.0")
			and ts.contains("beach_top") and tc.contains("beach_top")
			and ts.contains("wet_k") and tc.contains("wet_k")
			and ts.contains("vec3 sand = mix") and tc.contains("vec3 sand = mix"),
			"sand_band", "地形 GPU/CPU 两路径均有 沙滩色带(sand_k)+噪声岸线(beach_top)+湿沙压暗(wet_k)")
	# 海岸无草：地形草地层 / 地面草影
	_check(ts.contains("g_shore") and ts.contains("sh_shore") and tc.contains("g_shore") and tc.contains("sh_shore")
			and ts.contains("g_low = (0.72 + 0.28 * smoothstep(0.0, 60.0, g_ab)) * g_shore")
			and ts.contains("* sh_shore"),
			"terrain_grass_shore_cut", "草地层 g_low 与 S1 地面草影 sh_low 乘海岸掩码，沙滩/水下不生草不落草影")
	# 湿顶点：海平面封顶再下沉（CPU + GPU 路径）
	_check(world.contains("ry = minf(ry, sea) - sea_gap_at(")
			and ts.contains("hy = min(hy, sea_level) - gap;"),
			"wet_clamp", "CPU 环构建 ry=min(ry,sea)-gap / GPU 位移 hy=min(hy,sea_level)-gap（ocean=true 但 h>0 不出海面）")
	# 水面：近地平线封顶 + 远海下沉 + 间隙
	_check(world.contains("const SEA_DROP: float = 1.6")
			and world.contains("const SEA_FAR_SINK: float = 1.8")
			and world.contains("const SEA_GAP_NEAR: float = 4.2"),
			"sea_levels", "SEA_DROP=1.6 / SEA_FAR_SINK=1.8(>wave_amp1.4) / SEA_GAP_NEAR=4.2(>1.6+1.8)")
	_check(world.contains("sea - SEA_DROP - SEA_FAR_SINK")
			and world.contains("mat.set_shader_parameter(\"sky_col\", t[\"sky_mid\"])"),
			"sea_plane_sink_sky", "远海平面下沉 SEA_FAR_SINK；水面天空反射用 sky_mid（不再被地平线暖白洗灰）")
	# 水面雾色与地形同源（sRGB→线性）
	_check(tw.contains("pow(max(fog_color, vec3(0.0)), vec3(2.2))") and tw.contains("uniform vec3 fog_color : source_color"),
			"water_fog_matches_terrain", "toon_water 雾色先 pow(2.2) 线性化，和地形末尾 pow 同一色；远海不再比雾里地形/天空亮一档")
	# 覆盖场 / 成长 / 装饰 / 草场海岸排除
	_check(cf.contains("if not ocean and shore > 0.0:") and cf.contains("* DENSITY_GAIN * shore"),
			"coverage_shore_cut", "CoverageField 草密度乘 shore，h<=beach_height 为 0")
	_check(world.contains("var dens: float = clampf(climate * slope_cut * high_cut * low_boost, 0.0, 1.25) * shore")
			and world.contains("0.55, 1.35) * shore"),
			"traits_shore_cut", "grass_traits_at dens/growth 同乘 shore（沙滩/水下生长=0 实例塌缩）")
	_check(world.contains("if is_nan(h) or h < sea_v + beach_h:")
			and world.contains("water_fade: float = clampf((h - sea_v - beach_h) / 9.0, 0.0, 1.0)")
			and world.contains("water_fade: float = clampf((h - sea_v - beach_h) / 2.5, 0.0, 1.0)"),
			"decor_field_shore_cut", "稀疏装饰/高密度草场按 sea+beach_height 剔除并做各自淡出")
	# 草光照：SSS/rim 在 light() 内、世界方向转视图、随阴影可见度衰减、fragment 不再发光
	var frag_i: int = gw.find("void fragment()")
	var light_i: int = gw.find("void light()")
	var frag_src: String = gw.substr(frag_i, light_i - frag_i)
	var light_src: String = gw.substr(light_i)
	_check(not frag_src.contains("tip_color * sss") and not frag_src.contains("EMISSION +="),
			"grass_no_frag_emit", "fragment() 不再累加 SSS/rim 到 EMISSION（避免不随 shadow map 衰减的发光）")
	_check(light_src.contains("VIEW_MATRIX * vec4(normalize(sun_dir), 0.0)")
			and light_src.contains("mix(0.30, 1.0, vis)") and light_src.contains("tip_color * sss"),
			"grass_sss_view_space", "light()：sun_dir 经 VIEW_MATRIX 转视图空间与 VIEW 点乘；SSS/rim 随 vis 衰减")

	# 草影斑驳收敛（S1 地面草影对比度/抖动收敛）
	_check(ts.contains("float sh_dn = clamp(sh_dens * 1.35, 0.0, 1.0)")
			and ts.contains("float sh_q1 = 0.56 + 0.13 * (1.0 - sh_dn)")
			and ts.contains("float sh_jit = (bayer4(FRAGCOORD.xy) - 0.5) * 0.09"),
			"s1_dapple_softened", "S1 地面草影密度增益 1.6→1.35、最暗阶 0.53→0.56、抖动 0.06→0.09，大片黑白斑驳收敛")


func _light_dir_checks() -> void:
	for name in ["day", "dusk", "night"]:
		var anchor: Vector2 = SkyLookModel.anchors_for_theme(name)
		var b: Dictionary = SkyLookModel.sample(anchor.x, anchor.y)
		var ld: Vector3 = b["light_dir"]
		var sd: Vector3 = ToonStyle.THEMES[name]["sun_dir"]
		var d: float = (ld - sd).length()
		_check(d < 0.005, "theme_sun_dir_matches_sky_" + name,
				"THEMES.%s.sun_dir=%s vs SkyLookModel light_dir=%s  d=%.4f" % [
					name, str(sd.snapped(Vector3(0.001, 0.001, 0.001))),
					str(ld.snapped(Vector3(0.001, 0.001, 0.001))), d])


func _coverage_checks() -> void:
	var sp: Dictionary = ToonStyle.SHADER_PARAMS
	var beach_h: float = float(sp.get("beach_height", 4.0))
	var beach_f: float = float(sp.get("beach_fade", 1.8))
	var p: Dictionary = TerrainParams.params_for("default_v33")
	var gz: int = 21350  # z=170800m
	var beach_cells: Array = []
	var ocean_cells: Array = []
	var inland_cells: Array = []
	var bad_beach: int = 0
	var bad_ocean: int = 0
	for gx in range(-11530, -11450):
		var c: Dictionary = CoverageField.sample(gx, gz, SEED)
		var wx: float = (float(gx) + 0.5) * CoverageField.CELL_M
		var wz: float = (float(gz) + 0.5) * CoverageField.CELL_M
		var s: Dictionary = TerrainKernel.sample(SEED, wx / TerrainKernel.CELL_M, wz / TerrainKernel.CELL_M, p)
		var h: float = float(s["h"])
		var ocean: bool = bool(s["ocean"])
		var dens: float = float(c["grass_density"])
		if ocean or h <= beach_h:
			if dens > 0.0:
				if ocean:
					bad_ocean += 1
				else:
					bad_beach += 1
			if len(ocean_cells) < 2 and ocean:
				ocean_cells.append([gx, wx, h, dens, float(c["woody_prob"])])
			if len(beach_cells) < 2 and (not ocean) and h > 0.0 and h <= beach_h:
				beach_cells.append([gx, wx, h, dens, float(c["woody_prob"])])
		elif h > beach_h + beach_f + 4.0 and dens > 0.0:
			if len(inland_cells) < 2:
				inland_cells.append([gx, wx, h, dens, float(c["woody_prob"])])
	_check(beach_cells.size() > 0, "shore_band_found",
			"找到浅滩带格（0<h<=beach_height）：%s" % str(beach_cells))
	_check(bad_beach == 0 and bad_ocean == 0,
			"no_grass_on_beach_or_sea", "h<=beach_height 或海格 density=0（bad_beach=%d bad_ocean=%d）" % [bad_beach, bad_ocean])
	_check(inland_cells.size() > 0 and float(inland_cells[0][3]) > 0.0,
			"inland_grass_kept", "内陆格草密度>0（未被海岸排除误杀）：%s" % str(inland_cells))
