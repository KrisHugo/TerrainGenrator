extends SceneTree
## 临时诊断：确认 night 色板 texel 的编码口径（线性 vs sRGB）。
## 用法：Godot --path . --headless --script res://tools/probe_palette_gamma.gd

const ToonStyle = preload("res://scripts/ToonStyle.gd")

func _initialize() -> void:
	for name: String in ["day", "dusk", "night"]:
		var c: Color = Color.html("#3C5C63")
		var tex: ImageTexture = ToonStyle.palette_texture(name)
		var img: Image = tex.get_image()
		var px: Color = img.get_pixel(1, 1)   # grass / mid
		print("PALETTE %s Color.html=#3C5C63 -> (%.4f, %.4f, %.4f)" % [
			name, c.r, c.g, c.b])
		print("PALETTE %s texel(grass,mid) raw -> (%.4f, %.4f, %.4f) sRGB-display ~ (%.4f, %.4f, %.4f)" % [
			name, px.r, px.g, px.b,
			pow(px.r, 1.0 / 2.2), pow(px.g, 1.0 / 2.2), pow(px.b, 1.0 / 2.2)])
	quit()
