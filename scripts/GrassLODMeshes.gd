extends RefCounted
## 草海专用低模（L1 草簇卡 / L2 低模草丛 patch）。
##
## 设计原则：每一档换一种「表示」，不是把 L0 单片草降面。
## - L1（15–40m）：一坨草簇 = 2 片十字卡 × 每卡 6 株 = 12 株，每株 3 段。
##   一簇约 1.05m 宽 × 0.7~1.2m 高，60 三角形 / 84 顶点（10 株左右一卡，代替逐株小叶片）。
## - L2（40–100m）：低模草丛 patch = 3 片 60° 交叉 × 每片 7 片宽叶 = 21 株，每株 2 段。
##   一簇约 2.5m 宽 × 0.75~1.3m 高，63 三角形 / 105 顶点，远景看不到单片叶也成片。
## 顶点色：r = 逐株色调偏移（0..1），g = 逐株高低/相位偏移，b = 株序号归一化，a = 1。
## UV：x = 叶片横向 0..1，y = 根 0 → 尖 1（着色器 v_h 用）。法线按 叶面法线 → 叶尖朝上 混合。

const TerrainKernel := preload("res://scripts/TerrainKernel.gd")

const CLUMP_PLANES: int = 2
const CLUMP_BLADES: int = 6
const CLUMP_SEGMENTS: int = 3
const CLUMP_WIDTH: float = 1.05
const CLUMP_HEIGHT: float = 0.95
const CLUMP_BASE_HALF_W: float = 0.055
const CLUMP_CURVE: float = 0.22

const PATCH_PLANES: int = 3
const PATCH_BLADES: int = 7
const PATCH_SEGMENTS: int = 2
const PATCH_WIDTH: float = 2.5
const PATCH_HEIGHT: float = 1.0
const PATCH_BASE_HALF_W: float = 0.085
const PATCH_CURVE: float = 0.30


static func _h(a: int, b: int, sd: int) -> float:
	return float(TerrainKernel.hash2(a, b, sd))


## 通用：多面交叉卡 × 每面多株合成一个 mesh。
## 在「卡本地坐标」里 x = 横向、y = 高度、z = 卡法线方向（叶尖向外弯），再绕 Y 旋转卡角。
static func _build(planes: int, blades: int, segments: int, width: float, height: float,
		base_half_w: float, curve: float, sd: int) -> ArrayMesh:
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var cols := PackedColorArray()
	var idx := PackedInt32Array()
	var half_w := width * 0.5
	for p in range(planes):
		var ang: float = PI * float(p) / float(planes)
		var rot: Basis = Basis(Vector3.UP, ang)
		for b in range(blades):
			var bi: int = p * blades + b
			var h0: float = _h(bi, 11, sd)
			var h1: float = _h(bi, 23, sd)
			var h2: float = _h(bi, 37, sd)
			var h3: float = _h(bi, 51, sd)
			var h4: float = _h(bi, 67, sd)
			# 基座在卡宽上均匀铺开 + 小抖动；各株高度/外倾/半宽独立错开。
			var u: float = (float(b) + 0.5) / float(blades)
			var xb: float = (u - 0.5) * width * 0.86 + (h0 - 0.5) * width * 0.16
			var zb: float = (h1 - 0.5) * 0.16
			var hh: float = height * (0.72 + 0.52 * h2)
			var lean: float = (xb / maxf(half_w, 0.01)) * 0.30 * (0.45 + 0.55 * h3)
			# 叶片朝卡外侧或内侧弯（两面都有，剪影不整齐）。
			var bz: float = curve * (0.35 + 0.65 * h4) * (1.0 if ((bi % 2) == 0) else -1.0)
			var bw: float = base_half_w * (0.78 + 0.5 * h0)
			var tint: float = h2
			var ph: float = h1
			var col := Color(tint, ph, float(b) / float(maxi(blades - 1, 1)), 1.0)
			var base_i: int = verts.size()
			for s in range(segments):
				var t: float = float(s) / float(segments)
				var cx: float = xb + lean * t * t
				var cy: float = hh * t
				var cz: float = zb + bz * t * t
				var hw: float = bw * pow(1.0 - t, 0.72)
				var n: Vector3 = (rot * Vector3(0.0, 0.55 + 0.45 * t, 0.85 - 0.55 * t)).normalized()
				verts.append(rot * Vector3(cx - hw, cy, cz))
				verts.append(rot * Vector3(cx + hw, cy, cz))
				norms.append(n)
				norms.append(n)
				uvs.append(Vector2(0.0, t))
				uvs.append(Vector2(1.0, t))
				cols.append(col)
				cols.append(col)
			var tip: Vector3 = rot * Vector3(xb + lean, hh, zb + bz)
			verts.append(tip)
			norms.append(Vector3.UP)
			uvs.append(Vector2(0.5, 1.0))
			cols.append(Color(tint, ph, col.b, 1.0))
			var tip_i: int = verts.size() - 1
			for s in range(segments - 1):
				var q: int = base_i + s * 2
				idx.append_array([q, q + 1, q + 2, q + 1, q + 3, q + 2])
			var last: int = base_i + (segments - 1) * 2
			idx.append_array([last, last + 1, tip_i])
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_COLOR] = cols
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh: ArrayMesh = ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


static func build_clump() -> ArrayMesh:
	return _build(CLUMP_PLANES, CLUMP_BLADES, CLUMP_SEGMENTS, CLUMP_WIDTH, CLUMP_HEIGHT,
			CLUMP_BASE_HALF_W, CLUMP_CURVE, 4201)


static func build_patch() -> ArrayMesh:
	return _build(PATCH_PLANES, PATCH_BLADES, PATCH_SEGMENTS, PATCH_WIDTH, PATCH_HEIGHT,
			PATCH_BASE_HALF_W, PATCH_CURVE, 4203)
