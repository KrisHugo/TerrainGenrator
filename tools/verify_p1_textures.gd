extends SceneTree
## P1-3 纹理原地复用回归：验证 _make_tex_f32 同尺寸复用、像素确实更新、异尺寸重建。
## 用法：Godot --headless --path . --script res://tools/verify_p1_textures.gd

var _fails: Array[String] = []


func _check(ok: bool, label: String, detail: String) -> void:
	print(("PASS " if ok else "FAIL ") + label + " : " + detail)
	if not ok:
		_fails.append(label)


func _fill(v: float, count: int) -> PackedFloat32Array:
	var a: PackedFloat32Array = PackedFloat32Array()
	a.resize(count)
	for i in range(count):
		a[i] = v
	return a


func _initialize() -> void:
	var a: PackedFloat32Array = _fill(0.1, 8 * 8 * 4)
	var b: PackedFloat32Array = _fill(0.7, 8 * 8 * 4)
	var t1: ImageTexture = TerrainWorld._make_tex_f32(a, 8)
	var t2: ImageTexture = TerrainWorld._make_tex_f32(b, 8, t1)
	_check(t1 != null and t2 != null, "texture_created", "8x8 RGBAF 纹理创建成功")
	_check(t1.get_instance_id() == t2.get_instance_id(), "in_place_reuse",
		"同尺寸复用同一 ImageTexture 对象 %d" % t1.get_instance_id())
	# headless 用 dummy RenderingServer，get_image() 不反映 update()；
	# 像素回读只在显示模式有意义（已在 Vulkan Forward+ 下实测通过）。
	var headless: bool = DisplayServer.get_name() == "headless"
	if headless:
		print("SKIP pixels_updated : headless 渲染服务器不回写 get_image()，需显示模式验证")
	else:
		var px: Color = t1.get_image().get_pixel(0, 0)
		_check(absf(px.r - 0.7) < 0.001 and absf(px.g - 0.7) < 0.001,
			"pixels_updated", "update() 后像素 r=%.3f g=%.3f（新数据已上传）" % [px.r, px.g])
	var big: PackedFloat32Array = _fill(0.3, 16 * 16 * 4)
	var t3: ImageTexture = TerrainWorld._make_tex_f32(big, 16, t1)
	_check(t3.get_instance_id() != t1.get_instance_id(), "size_change_rebuild",
		"尺寸 8->16 必须新建纹理 %d != %d" % [t3.get_instance_id(), t1.get_instance_id()])
	_check(t3.get_width() == 16 and t3.get_height() == 16, "new_size_correct",
		"新纹理尺寸 %dx%d" % [t3.get_width(), t3.get_height()])
	print("P1TEXTURE_VERIFY fail=%d %s" % [_fails.size(), str(_fails)])
	quit(0 if _fails.is_empty() else 1)
