extends RefCounted
## 验收 demo 专用：按 height_map 生成贴合的地形底板。
## 目的：密度图的低密度区不再露出天空，跟真实主场景（有 TerrainWorld）一致。
## 注意：这只是验收布景，不参与 GrassScatter 的撒点/剔除逻辑。

const BASE_Y: float = 579.772495
const HEIGHT_SCALE: float = 87.121582


static func add(root: Node, himg: Image, rect: Rect2, res: int = 160) -> MeshInstance3D:
	var verts := PackedVector3Array()
	var uvs := PackedVector2Array()
	var idx := PackedInt32Array()
	var iw: int = himg.get_width()
	var ih: int = himg.get_height()
	for j in range(res + 1):
		for i in range(res + 1):
			var u: float = float(i) / float(res)
			var v: float = float(j) / float(res)
			var px: int = clampi(int(u * float(iw - 1)), 0, iw - 1)
			var py: int = clampi(int(v * float(ih - 1)), 0, ih - 1)
			var h: float = BASE_Y + himg.get_pixel(px, py).r * HEIGHT_SCALE - 0.12
			verts.append(Vector3(rect.position.x + u * rect.size.x, h, rect.position.y + v * rect.size.y))
			uvs.append(Vector2(u, v))
	for j in range(res):
		for i in range(res):
			var a: int = j * (res + 1) + i
			var b: int = a + 1
			var c: int = a + res + 1
			var d: int = c + 1
			idx.append_array([a, c, b, b, c, d])
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var mi := MeshInstance3D.new()
	mi.name = "DemoTerrainFloor"
	mi.mesh = mesh
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.26, 0.34, 0.15)
	mat.roughness = 1.0
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mi.material_override = mat
	root.add_child(mi)
	return mi
