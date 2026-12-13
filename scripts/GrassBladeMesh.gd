extends RefCounted
## 任务 1：程序化草叶网格（Godot 4.7 / Forward+）。
##
## 设计依据（已实际阅读）：
## - Godot 官方《Using MultiMeshInstance3D》《Optimization using MultiMeshes》：
##   源 mesh 先建好，再由 MultiMesh 复制实例；每实例数据走 INSTANCE_CUSTOM。
##   本文件只负责"源 mesh"，不涉及实例化/密度。
## - godotshaders.com《my grass》：《Billboard Grass with Wind》：
##   叶高用 UV.y 归一、风摆权重随 UV.y / 顶点色渐变、NORMAL 统一朝上。
##
## 几何约定（供后续风力 shader 直接使用）：
## - 2 片叶十字交叉（第二片绕 Y 轴 90°），每片 4 段 / 5 圈 + 1 尖点。
## - 尺寸：叶带基宽 0.08m、高 1.20m；带自然弧度（面内 + 面外双向弯曲）。
## - COLOR.r = 风 mask：根部 0、尖端 1（线性沿高度）。
##   COLOR.g = 片内横向 -1/+1（尖端 0），COLOR.b = 叶片编号 0/1。
## - UV.y = 根部 0、尖端 1；UV.x = 0/1（尖端 0.5）。
## - 法线：按弯曲切线解析求得并沿叶高平滑过渡，尖端精确为 (0,1,0)；
##   不是逐面 flat shading（同一圈左右顶点共享同一解析法线）。

const WIDTH: float = 0.08          # 叶带根部宽度（米）
const HEIGHT: float = 1.20         # 叶高（米）
const SEGMENTS: int = 4            # 片数：4 段
const BLADE_COUNT: int = 2         # 十字交叉 2 片
const BEND_IN: float = 0.065       # 面内弯曲（正面可见的弧度，m）
const BEND_OUT: float = 0.055      # 面外弯曲（侧面可见，法线自然上扬，m）
const TAPER_POW: float = 0.7       # 叶宽收尖指数


static func _normal_at(t: float) -> Vector3:
	#  ribbon 沿 t 的切线：dC/dt = (2*BEND_IN*t, HEIGHT, -2*BEND_OUT*t)
	#  宽度方向 S=(1,0,0)，面法线 = normalize(cross(S, T)) = (0, -T.z, T.y)
	var tangent: Vector3 = Vector3(2.0 * BEND_IN * t, HEIGHT, -2.0 * BEND_OUT * t)
	var n: Vector3 = Vector3(0.0, -tangent.z, tangent.y).normalized()
	# 线性连续地把法线从面法线抬向 UP：逐圈只转 ~20-27°，不会出现突变刻面。
	# 尖端在 build() 里精确写成 UP，与 k=1 的极限一致。
	return n.lerp(Vector3.UP, t).normalized()


static func build() -> ArrayMesh:
	var verts: PackedVector3Array = PackedVector3Array()
	var norms: PackedVector3Array = PackedVector3Array()
	var cols: PackedColorArray = PackedColorArray()
	var uvs: PackedVector2Array = PackedVector2Array()
	var indices: PackedInt32Array = PackedInt32Array()
	var rot90: Basis = Basis().rotated(Vector3.UP, PI * 0.5)

	for blade in range(BLADE_COUNT):
		var rot: Basis = rot90 if blade == 1 else Basis()
		var base: int = verts.size()

		for i in range(SEGMENTS):
			var t: float = float(i) / float(SEGMENTS)
			var center: Vector3 = Vector3(
				BEND_IN * t * t,
				HEIGHT * t,
				-BEND_OUT * t * t
			)
			var half: float = WIDTH * 0.5 * pow(1.0 - t, TAPER_POW)
			var n: Vector3 = (rot * _normal_at(t)).normalized()
			# 左缘
			verts.append(rot * (center + Vector3(-half, 0.0, 0.0)))
			norms.append(n)
			cols.append(Color(t, -1.0, float(blade), 1.0))
			uvs.append(Vector2(0.0, t))
			# 右缘
			verts.append(rot * (center + Vector3(half, 0.0, 0.0)))
			norms.append(n)
			cols.append(Color(t, 1.0, float(blade), 1.0))
			uvs.append(Vector2(1.0, t))

		# 尖端：单独一个顶点，法线精确朝上，风 mask = 1，UV.y = 1。
		var tip: Vector3 = Vector3(BEND_IN, HEIGHT, -BEND_OUT)
		verts.append(rot * tip)
		norms.append(Vector3.UP)
		cols.append(Color(1.0, 0.0, float(blade), 1.0))
		uvs.append(Vector2(0.5, 1.0))
		var tip_idx: int = verts.size() - 1

		# 三角化：3 个梯形 + 1 个尖端三角 = 7 三角形/片。
		for i in range(SEGMENTS - 1):
			var l0: int = base + i * 2
			var r0: int = l0 + 1
			var l1: int = l0 + 2
			var r1: int = l0 + 3
			indices.append(l0)
			indices.append(r0)
			indices.append(l1)
			indices.append(r0)
			indices.append(r1)
			indices.append(l1)
		var ll: int = base + (SEGMENTS - 1) * 2
		var rr: int = ll + 1
		indices.append(ll)
		indices.append(rr)
		indices.append(tip_idx)

	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_COLOR] = cols
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## 数值验收：返回所有可被断言的几何量。
static func inspect(mesh: Mesh) -> Dictionary:
	var aabb: AABB = mesh.get_aabb()
	var arr: Array = mesh.surface_get_arrays(0)
	var v: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
	var n: PackedVector3Array = arr[Mesh.ARRAY_NORMAL]
	var c: PackedColorArray = arr[Mesh.ARRAY_COLOR]
	var uv: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV]
	var idx: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
	var root_r: float = 0.0
	var root_uv: float = 0.0
	var tip_r: float = 0.0
	var tip_n: Vector3 = Vector3.ZERO
	var tip_uv: float = 0.0
	for i in range(v.size()):
		if is_equal_approx(v[i].y, 0.0):
			root_r = maxf(root_r, c[i].r)
			root_uv = maxf(root_uv, uv[i].y)
		if is_equal_approx(v[i].y, HEIGHT):
			tip_r = maxf(tip_r, c[i].r)
			tip_uv = maxf(tip_uv, uv[i].y)
			if n[i].distance_to(Vector3.UP) < tip_n.distance_to(Vector3.UP) or tip_n == Vector3.ZERO:
				tip_n = n[i]
	var normals_variance: float = 0.0
	# 相邻圈法线不应突变（平滑法线的数值证据）。
	for b in range(BLADE_COUNT):
		for i in range(SEGMENTS - 1):
			var a: int = b * (SEGMENTS * 2 + 1) + i * 2
			normals_variance = maxf(normals_variance, n[a].angle_to(n[a + 2]))
	return {
		"vertices": v.size(),
		"triangles": idx.size() / 3,
		"aabb_size": aabb.size,
		"strip_width": WIDTH,
		"height": aabb.size.y,
		"silhouette_width": aabb.size.x,
		"aspect": aabb.size.y / maxf(aabb.size.x, 0.0001),
		"segments": SEGMENTS,
		"cross_blades": BLADE_COUNT,
		"color_r_root": root_r,
		"color_r_tip": tip_r,
		"uv_y_root": root_uv,
		"uv_y_tip": tip_uv,
		"tip_normal": tip_n,
		"max_ring_normal_angle_deg": rad_to_deg(normals_variance),
	}
