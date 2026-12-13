class_name CloudField
extends Node3D
## 程序化云场：完全自生成几何，零外部模型/贴图。
##
## 移植自 tennis/CloudField.gd 的赛璐璐云片路径，按地形生成器的公里级尺度放大：
##   网球场半径 58~180m  → 这里 2.4km~16km；
##   云高 18~46m        → 这里 3km~9km（地形雪峰可达 8km，云必须压过山脊）。
## 三个深度带各合并成一张网格，整场只有 3 个 draw call。
##
## 顶点色契约（与 toon_cloud_banks.gdshader 一致）：
##   R = 层 id(0/0.5/1) / G = 密度 / B = 轮廓距离 / A = 变体。
## 云场挂在主场景根节点下，每帧水平跟随相机（云永远在天边，玩家走到哪都一样）。

const SIDES := 8
const RINGS := 3

var _shader: Shader = null
var _bands: Array = []

## 相机跟随开关：云中心吸附到相机的 XZ，高度固定在 FOLLOW_Y。
@export var follow_camera: bool = true
@export var follow_y: float = 0.0


func setup(shader_res: Shader) -> void:
	_shader = shader_res
	build()


func build() -> void:
	for b in _bands:
		var node: Node = b.get("node")
		if node != null and is_instance_valid(node):
			node.queue_free()
	_bands.clear()
	if _shader == null:
		return

	# 三带：远带低而宽铺满地平线，中带错层留缝，近带少量薄片。
	# y 是相对 follow_y 的高度；s 是云片缩放（米）。
	# 云在视点之上足够高、水平铺得足够开，才读成"天上的散云"而不是"贴脸白板"。
	# 仰角 ≈ atan(y/r)：远带 ~20°、中带 ~32°、近带 ~50°，但数量/覆盖逐带递减，
	# 头顶（>60°）基本留空 —— 保留大片蓝天和太阳/月亮。
	var cfgs: Array = [
		{"count": 7, "r0": 11000.0, "r1": 18000.0, "y0": 6200.0, "y1": 9000.0,
		 "s0": 700.0, "s1": 1200.0, "alpha": 0.96, "haze": 0.55, "priority": -4,
		 "coverage": 0.38, "variants": [0, 0, 2, 3]},
		{"count": 5, "r0": 7000.0, "r1": 11000.0, "y0": 5200.0, "y1": 7800.0,
		 "s0": 380.0, "s1": 620.0, "alpha": 0.90, "haze": 0.30, "priority": -3,
		 "coverage": 0.30, "variants": [0, 1, 2, 2]},
		{"count": 3, "r0": 4000.0, "r1": 7000.0, "y0": 4200.0, "y1": 6200.0,
		 "s0": 200.0, "s1": 340.0, "alpha": 0.72, "haze": 0.10, "priority": -2,
		 "coverage": 0.24, "variants": [1, 2, 3]},
	]

	for i in cfgs.size():
		var cfg: Dictionary = cfgs[i]
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		var rng := RandomNumberGenerator.new()
		rng.seed = 20261212 + i * 7919
		var vertex_index := 0

		for k in int(cfg["count"]):
			var angle := TAU * (float(k) + rng.randf_range(-0.38, 0.38)) / float(cfg["count"])
			var radius := rng.randf_range(float(cfg["r0"]), float(cfg["r1"]))
			var anchor := Vector3(cos(angle) * radius,
					rng.randf_range(float(cfg["y0"]), float(cfg["y1"])),
					sin(angle) * radius)
			var variants: Array = cfg["variants"]
			var variant: int = variants[rng.randi_range(0, variants.size() - 1)]
			var scale := rng.randf_range(float(cfg["s0"]), float(cfg["s1"]))
			for slab in _make_slabs(variant, rng):
				var center: Vector3 = anchor + slab["offset"] * scale
				var radii: Vector3 = slab["radii"] * scale
				vertex_index = _add_slab(st, center, radii, float(slab["density"]),
						float(slab["tier"]), float(variant) * 0.25, rng, vertex_index)

		var mesh: ArrayMesh = st.commit()
		var mi := MeshInstance3D.new()
		mi.name = "CloudBand%d" % i
		mi.mesh = mesh
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		# 云中心固定在原点，靠 follow_camera 把整场拖到相机 XZ；用巨大 AABB
		# 免得视锥剔除按单块云算把整带剔掉。
		mi.custom_aabb = AABB(Vector3(-20000.0, 2000.0, -20000.0),
				Vector3(40000.0, 9000.0, 40000.0))
		var mat := ShaderMaterial.new()
		mat.shader = _shader
		mat.render_priority = int(cfg["priority"])
		mat.set_shader_parameter("alpha_scale", float(cfg["alpha"]))
		mat.set_shader_parameter("haze", float(cfg["haze"]))
		mat.set_shader_parameter("coverage", float(cfg["coverage"]))
		mi.material_override = mat
		add_child(mi)
		_bands.append({"node": mi, "mat": mat})


## 把 SkyLookModel 的一包参数灌进三条深度带（各自独立 ShaderMaterial）。
func update_bundle(st: Dictionary) -> void:
	for b in _bands:
		var mat: ShaderMaterial = b.get("mat")
		if mat == null:
			continue
		mat.set_shader_parameter("cloud_light", st.get("cloud_light", Color.WHITE))
		mat.set_shader_parameter("cloud_shadow", st.get("cloud_shadow", Color.WHITE))
		mat.set_shader_parameter("cloud_haze", st.get("cloud_haze", Color.WHITE))
		mat.set_shader_parameter("cloud_rim", st.get("cloud_rim", Color.WHITE))
		mat.set_shader_parameter("cloud_rim_energy", st.get("cloud_rim_energy", 0.45))
		mat.set_shader_parameter("sun_dir", st.get("sun_dir", Vector3.UP))
		mat.set_shader_parameter("rim_dir", st.get("rim_dir", Vector3.UP))
		mat.set_shader_parameter("bands", clampf(float(st.get("bands", 3.0)) * 0.5, 0.0, 8.0))


func update_params(t: float, wind: Vector2, wspd: float) -> void:
	for b in _bands:
		var mat: ShaderMaterial = b.get("mat")
		if mat == null:
			continue
		mat.set_shader_parameter("time", t)
		mat.set_shader_parameter("wind_dir", wind)
		mat.set_shader_parameter("wind_speed", wspd)


func _process(_delta: float) -> void:
	if not follow_camera:
		return
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	global_position = Vector3(cam.global_position.x, follow_y, cam.global_position.z)


# ---------------------------------------------------------------------------
# 赛璐璐云片：3~4 层水平云板 + 少量碎片，radii.y 压到 x 的 1/3~1/4.5。
# tier 只有 0/1/2 三档，_add_slab() 写成顶点色 R = tier * 0.5。
# ---------------------------------------------------------------------------
func _make_slabs(variant: int, rng: RandomNumberGenerator) -> Array:
	var out: Array = []
	var layers := 3 + (1 if rng.randf() < 0.35 else 0)
	var tiers := [0.0, 1.0, 2.0, 2.0]
	match variant:
		0: # 宽扁云坝：远带主力，横向连成一片
			for i in layers:
				var t := float(i) / float(maxi(layers - 1, 1))
				var width := lerpf(9.0, 6.2, t) * rng.randf_range(0.88, 1.12)
				out.append({
					"offset": Vector3(rng.randf_range(-2.4, 2.4), 1.6 * float(i),
							rng.randf_range(-1.8, 1.8)),
					"radii": Vector3(width, width / rng.randf_range(3.0, 4.5),
							rng.randf_range(3.8, 5.4) * lerpf(1.0, 0.82, t)),
					"density": rng.randf_range(0.72, 1.0) - t * 0.08,
					"tier": tiers[i],
				})
		1: # 塔状：窄一些、层距更大
			for i in layers:
				var t := float(i) / float(maxi(layers - 1, 1))
				var width := lerpf(6.4, 3.8, t) * rng.randf_range(0.88, 1.12)
				out.append({
					"offset": Vector3(rng.randf_range(-1.6, 1.6), 2.0 * float(i),
							rng.randf_range(-1.4, 1.4)),
					"radii": Vector3(width, width / rng.randf_range(3.0, 4.4),
							rng.randf_range(3.0, 4.2) * lerpf(1.0, 0.78, t)),
					"density": rng.randf_range(0.66, 0.96) - t * 0.06,
					"tier": tiers[i],
				})
		2: # 花椰菜：2x2 网格错开，留小缝
			for i in layers:
				var gx := float(i % 2) - 0.5
				var gz := float(i / 2) - 0.5
				var width := rng.randf_range(5.2, 7.6)
				out.append({
					"offset": Vector3(gx * 7.0 + rng.randf_range(-0.8, 0.8),
							1.3 * float(i), gz * 5.4 + rng.randf_range(-0.8, 0.8)),
					"radii": Vector3(width, width / rng.randf_range(3.0, 4.4),
							rng.randf_range(3.0, 4.4)),
					"density": rng.randf_range(0.64, 0.94),
					"tier": tiers[i],
				})
		_: # 破碎薄片：近带补缝隙
			for i in maxi(layers - 1, 2):
				var width := rng.randf_range(4.4, 7.0)
				out.append({
					"offset": Vector3(rng.randf_range(-5.0, 5.0), 1.2 * float(i),
							rng.randf_range(-2.4, 2.4)),
					"radii": Vector3(width, width / rng.randf_range(4.2, 5.6),
							rng.randf_range(2.6, 3.8)),
					"density": rng.randf_range(0.42, 0.72),
					"tier": tiers[i],
				})
	return out


## 平顶平底的八边形云板。顶点色：R=层 id(0/0.5/1)、G=密度、B=轮廓距离、A=变体。
func _add_slab(st: SurfaceTool, center: Vector3, radii: Vector3, density: float,
		tier: float, variant: float, rng: RandomNumberGenerator, base_index: int) -> int:
	var idx := base_index
	var jitter := rng.randf_range(-0.025, 0.025)
	var d: float = clampf(density + jitter, 0.0, 1.0)
	var tr: float = clampf(tier, 0.0, 1.0)

	st.set_color(Color(tr, d, 0.0, variant))
	st.set_normal(Vector3.DOWN)
	st.add_vertex(center + Vector3(0.0, -radii.y, 0.0))
	idx += 1

	var ring := SIDES + 1
	var ring_start := idx
	for y in RINGS + 1:
		var t := float(y) / float(RINGS)
		var profile := 0.86 + 0.14 * sin(PI * t)
		var hy := lerpf(-1.0, 1.0, t)
		for x in ring:
			var phi := float(x) / float(SIDES) * TAU
			var cx := cos(phi)
			var cz := sin(phi)
			var pos := center + Vector3(cx * radii.x * profile, hy * radii.y,
					cz * radii.z * profile)
			st.set_color(Color(tr, d, 1.0, variant))
			st.set_normal(Vector3(cx / maxf(radii.x, 0.001), 0.12,
					cz / maxf(radii.z, 0.001)).normalized())
			st.add_vertex(pos)
			idx += 1

	var top_center := idx
	st.set_color(Color(tr, d, 0.0, variant))
	st.set_normal(Vector3.UP)
	st.add_vertex(center + Vector3(0.0, radii.y, 0.0))
	idx += 1

	# 底盖扇形（法线朝下）
	for x in SIDES:
		st.add_index(base_index)
		st.add_index(ring_start + x)
		st.add_index(ring_start + x + 1)
	# 侧壁：外法线朝外
	for y in RINGS:
		for x in SIDES:
			var a := ring_start + y * ring + x
			var b := a + 1
			var c := a + ring
			var e := c + 1
			st.add_index(a)
			st.add_index(c)
			st.add_index(b)
			st.add_index(b)
			st.add_index(c)
			st.add_index(e)
	# 顶盖扇形：反绕
	for x in SIDES:
		st.add_index(top_center)
		st.add_index(ring_start + RINGS * ring + x + 1)
		st.add_index(ring_start + RINGS * ring + x)
	return idx
