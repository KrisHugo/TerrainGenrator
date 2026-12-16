extends SceneTree
## P10（S2）三档 LOD 重构验收（无头可跑）：
##  1) 几何契约：L0 单株草叶 / L1 草簇卡（clump）/ L2 低模 patch 均存在，
##     顶点色/UV/法线完整，三角面数、尺寸符合「每档换一种表示」的设计；
##  2) 环带契约：TIER_COUNT=3、半径 100m、stride [1,8,32]、三档池 [40000,20800,22400]、
##     运行时三档均有实例且总密度未削弱；100m 外不再画草几何（tier=-1）；
##  3) 着色器契约：L0/L1/L2 风动/法线/色调分支存在，L2 在 74→100m dither 渐隐，
##     旧远带（patch_normal_tex / far_band）已移除，雾为连续 smoothstep 未量化；
##  4) L3 地形草地层：地形两套着色器都含同源覆盖场 + 草色底 + 细碎斑点 + 300m 渐隐，
##     色板与草叶同源（ToonStyle 单点调参 + TerrainWorld 注入），运行时材质参数一致。
## 用法：Godot --path . --headless --script res://tools/verify_s2_lod.gd

const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const OUT := "E:/GodotProjects/TerrainGenrator/baseline/s2"
const GrassLODMeshes := preload("res://scripts/GrassLODMeshes.gd")
const GrassBladeMesh := preload("res://scripts/GrassBladeMesh.gd")

var _main: Node
var _world
var _player
var _high
var _frame: int = 0
var _fails: int = 0
var _lines: Array[String] = []
var _done: bool = false


func _check(ok: bool, name: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + name + " : " + detail)
	print(("PASS " if ok else "FAIL "), name, " : ", detail)
	if not ok:
		_fails += 1


func _read(path: String) -> String:
	var f: FileAccess = FileAccess.open(path, FileAccess.READ)
	if f == null:
		return ""
	var s: String = f.get_as_text()
	f.close()
	return s


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	# ---- 静态：三档几何/着色器契约 ----
	var gs: String = _read("res://scripts/GrassScatter.gd")
	var gw: String = _read("res://shaders/grass_wind.gdshader")
	var ts: String = _read("res://shaders/toon_terrain.gdshader")
	var tc: String = _read("res://shaders/toon_terrain_cpu.gdshader")
	var tw: String = _read("res://scripts/TerrainWorld.gd")
	var sty: String = _read("res://scripts/ToonStyle.gd")

	_check(gs.contains("const TIER_COUNT: int = 3") and gs.contains("QUOTA_STEPS: Array[int] = [1, 8, 32]"),
			"tier_config", "三档 TIER_COUNT=3，stride=[1,8,32]")
	_check(gs.contains("var radius: float = 100.0") and gs.contains("var lod_far: float = 100.0"),
			"radius_100", "草海半径=100m，lod_far=100m（之外交地形草地层）")
	_check(gs.contains("GrassLODMeshes.build_clump") and gs.contains("GrassLODMeshes.build_patch")
			and gs.contains("GrassBladeMesh.build"),
			"tier_meshes", "L0=GrassBladeMesh / L1=build_clump / L2=build_patch")
	_check(not gs.contains("FAR_INDEX") and not gs.contains("_far_patch_mesh")
			and not gs.contains("far_band_"),
			"old_far_band_removed", "旧 300m 远端大贴片带代码已删除")
	_check(gw.contains("lod_tier == 0 ? 1.0") and gw.contains("lod_tier == 1 ? 0.28 : 0.0")
			and gw.contains("lod_tier == 1 ? 0.72 : 0.50"),
			"shader_tier_wind", "L0 逐株风 1.0 / L1 卡级风 0.28 / L2 风 0.50")
	_check(gw.contains("mix(NORMAL, vec3(0.0, 1.0, 0.0), 0.35)") and gw.contains("mix(0.80, 1.16, v_btint)"),
			"shader_tier_look", "L1/L2 法线混 UP，逐株色调扰动来自顶点色 r")
	_check(gw.contains("float fade2 = 1.0 - smoothstep(far_dist - 26.0, far_dist, d2)"),
			"l2_fade_74_100", "L2 在 74→100m dither 渐隐")
	_check(not gw.contains("patch_normal_tex") and not gw.contains("far_band"),
			"shader_old_far_removed", "草着色器无旧远带法线贴图/混合分支")
	_check(not gw.contains("floor(f * 6.0") and not ts.contains("floor(f * 6.0")
			and not tc.contains("floor(f * 6.0"),
			"fog_not_quantized", "草/地形雾统一连续 smoothstep，无 6 档量化（消除高空同心色弧）")
	_check(ts.contains("S2 草地层") and ts.contains("grass_ground_strength")
			and ts.contains("grass_ground_end") and ts.contains("g_band"),
			"terrain_l3_layer", "主地形着色器含 L3 草地层与 300m 渐隐带")
	_check(tc.contains("S2 草地层") and tc.contains("grass_root_col") and tc.contains("grass_dry_col")
			and tc.contains("g_dark_sp"),
			"cpu_terrain_l3_layer", "CPU 回退地形着色器同步 L3 草地层")
	_check(sty.contains("\"grass_ground_strength\": 0.92")
			and sty.contains("\"grass_ground_end\": 300.0")
			and sty.contains("\"grass_ground_fade\": 110.0")
			and not sty.contains("grass_carpet"),
			"style_params_l3", "ToonStyle 单点表含 L3 参数且移除旧 carpet 参数")
	_check(tw.contains("grass_ground_strength") and tw.contains("grass_root_col")
			and tw.contains("palette_color(_theme, 1, 1) * 0.72")
			and tw.contains("palette_color(_theme, 1, 2)"),
			"palette_sync", "TerrainWorld 注入的草色与 GrassScatter.apply_theme 同源")

	# ---- 几何：三档网格结构与尺寸 ----
	var clump: ArrayMesh = GrassLODMeshes.build_clump()
	var patch: ArrayMesh = GrassLODMeshes.build_patch()
	var blade: ArrayMesh = GrassBladeMesh.build()
	_check_mesh("l0_blade", blade, 14, 0.30, 1.0, 1.4)
	_check_mesh("l1_clump", clump, 60, 1.25, 0.80, 1.45)
	_check_mesh("l2_patch", patch, 63, 2.60, 0.80, 1.55)
	var ca: Dictionary = _arrays(clump)
	var caabb: AABB = clump.get_aabb()
	var paabb: AABB = patch.get_aabb()
	_check(caabb.size.x >= 0.55 and caabb.size.x <= 1.6 and paabb.size.x >= 1.9 and paabb.size.x <= 2.9,
			"l1_l2_footprint", "L1 簇宽 %.2f m（约 1m 一坨）/ L2 patch 宽 %.2f m（成片低模）" % [
				caabb.size.x, paabb.size.x])
	_check(paabb.size.y > 0.9 and paabb.size.y < 1.5 and caabb.size.y > 0.9 and caabb.size.y < 1.4,
			"l1_l2_height", "L1 高 %.2f m / L2 高 %.2f m（与 L0 草高一致量级）" % [caabb.size.y, paabb.size.y])
	var cols: PackedColorArray = ca["colors"]
	var rmin: float = 1.0
	var rmax: float = 0.0
	var bmin: float = 1.0
	var bmax: float = 0.0
	for c: Color in cols:
		rmin = minf(rmin, c.r)
		rmax = maxf(rmax, c.r)
		bmin = minf(bmin, c.b)
		bmax = maxf(bmax, c.b)
	_check(rmax - rmin > 0.15 and bmin < 0.02 and bmax > 0.98,
			"vertex_color_tint", "L1 顶点色：逐株色调 r∈[%.2f,%.2f]，株序号 b∈[%.2f,%.2f]" % [
				rmin, rmax, bmin, bmax])

	# ---- 运行时 ----
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_high = _main.get_node("HighDensityGrass")


func _arrays(mesh: ArrayMesh) -> Dictionary:
	var a: Array = mesh.surface_get_arrays(0)
	return {
		"verts": a[Mesh.ARRAY_VERTEX],
		"normals": a[Mesh.ARRAY_NORMAL],
		"uvs": a[Mesh.ARRAY_TEX_UV],
		"colors": a[Mesh.ARRAY_COLOR],
		"idx": a[Mesh.ARRAY_INDEX],
	}


func _check_mesh(tag: String, mesh: ArrayMesh, want_tris: int, max_x: float,
		min_y: float, max_y: float) -> void:
	if mesh == null or mesh.get_surface_count() != 1:
		_check(false, tag + "_surface", "网格为空或面数 != 1")
		return
	var a: Dictionary = _arrays(mesh)
	var verts: PackedVector3Array = a["verts"]
	var idx: PackedInt32Array = a["idx"]
	var has_col: bool = (a["colors"] as PackedColorArray).size() == verts.size()
	var has_uv: bool = (a["uvs"] as PackedVector2Array).size() == verts.size()
	var has_n: bool = (a["normals"] as PackedVector3Array).size() == verts.size()
	var tris: int = idx.size() / 3
	var bb: AABB = mesh.get_aabb()
	_check(tris == want_tris and has_col and has_uv and has_n
			and bb.size.x <= max_x and bb.size.y >= min_y and bb.size.y <= max_y,
			tag + "_mesh", "三角=%d 顶点=%d 色/UV/法线=%s 尺寸=(%.2f, %.2f, %.2f)m" % [
				tris, verts.size(), str(has_col and has_uv and has_n),
				bb.size.x, bb.size.y, bb.size.z])


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _settled() -> bool:
	if not _rings_ready() or bool(_world._decor_busy):
		return false
	var sc: Node = _high.scatter
	if sc == null or not is_instance_valid(sc):
		return false
	var st: Dictionary = sc.stats()
	if bool(st.get("busy", true)) or not bool(st.get("gpu_ready", false)) or int(st.get("total", 0)) <= 0:
		return false
	return int(st.get("gpu_ring_missing", 99)) == 0 and int(st.get("gpu_dense_pending", 99)) == 0


func _runtime_checks() -> void:
	var sc: Node = _high.scatter
	var st: Dictionary = sc.stats()
	var tiers: Array = st.get("tiers", [])
	_check(tiers.size() == 3 and int(tiers[0]) > 0 and int(tiers[1]) > 0 and int(tiers[2]) > 0,
			"runtime_three_tiers", "三档实例 tiers=%s total=%d" % [str(tiers), int(st.get("total", 0))])
	_check(int(st.get("total", 0)) >= 45000,
			"runtime_density", "三档合计 %d 株（半径 100m）" % int(st.get("total", 0)))
	_check(int(st.get("tiers", []).size()) == 3 and (st.get("gpu_ring_instances", []) as Array) == tiers
			and (st.get("tiers", []) as Array) == (st.get("packed", []) as Array),
			"runtime_stats_consistent", "stats tiers == gpu_ring_instances == packed")
	_check((st.get("gpu_ring_cells", []) as Array) == [25, 104, 448]
			and (st.get("gpu_ring_pools", []) as Array) == [40000, 20800, 22400],
			"runtime_rings", "环带格=%s 池=%s" % [str(st.get("gpu_ring_cells")), str(st.get("gpu_ring_pools"))])
	# L3 材质参数：TerrainWorld 注入与色板一致
	var mat: ShaderMaterial = _world.get("_terrain_mat")
	if mat != null:
		var strength: float = float(mat.get_shader_parameter("grass_ground_strength"))
		var end_m: float = float(mat.get_shader_parameter("grass_ground_end"))
		var fade_m: float = float(mat.get_shader_parameter("grass_ground_fade"))
		var root_v: Variant = mat.get_shader_parameter("grass_root_col")
		var theme: String = str(_world.get("_theme"))
		var want_root: Color = ToonStyle.palette_color(theme, 1, 1) * 0.72
		var got_root: Vector3 = root_v if root_v is Vector3 else Vector3.ZERO
		_check(absf(strength - 0.92) < 0.001 and absf(end_m - 300.0) < 0.01
				and absf(fade_m - 110.0) < 0.01,
				"terrain_material_l3_params", "strength=%.2f end=%.0fm fade=%.0fm" % [
					strength, end_m, fade_m])
		_check(absf(got_root.x - want_root.r) < 0.002 and absf(got_root.y - want_root.g) < 0.002
				and absf(got_root.z - want_root.b) < 0.002 and got_root.length() > 0.05,
				"terrain_material_palette", "grass_root_col=%s 与色板(1,1)*0.72 同源" % str(got_root))
	else:
		_check(false, "terrain_material_l3_params", "_terrain_mat 为空")


func _process(_delta: float) -> bool:
	if _done:
		return true
	_frame += 1
	if _frame > 3000:
		_check(false, "timeout", "frame=%d" % _frame)
		_finish()
		return true
	if _frame == 2:
		var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
		_player.global_position = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
		_world.center = Vector2(SPAWN.x, SPAWN.z)
		_world.recentre(true)
		return false
	if not _settled():
		return false
	_runtime_checks()
	_finish()
	return true


func _finish() -> void:
	_done = true
	var fp: FileAccess = FileAccess.open(OUT + "/s2_lod_report.txt", FileAccess.WRITE)
	if fp != null:
		fp.store_string("P10 S2 三档 LOD 重构验收\n\n")
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.store_string("\n总判定: " + ("通过" if _fails == 0 else "失败") + "\n")
		fp.close()
	print("S2_LOD_VERIFY n=%d fail=%d %s" % [_lines.size() - _fails, _fails, str(_fails)])
	quit(0 if _fails == 0 else 1)
