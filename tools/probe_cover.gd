extends SceneTree

func _init() -> void:
	var w: TerrainWorld = TerrainWorld.new()
	root.add_child(w)
	w._apply_config()
	var cx: float = -94000.0
	var cz: float = 170800.0
	var sum: float = 0.0
	var n: int = 0
	for j in range(-13, 14):
		for i in range(-13, 14):
			var c: float = w.grass_cover_at(cx + float(i) * 8.0, cz + float(j) * 8.0)
			sum += c
			n += 1
	print("COVER avg=", sum / float(n), " center=", w.grass_cover_at(cx, cz))
	quit()
