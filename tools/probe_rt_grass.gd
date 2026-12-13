extends SceneTree

func _init() -> void:
	var w: TerrainWorld = TerrainWorld.new()
	root.add_child(w)
	w._apply_config()
	await process_frame
	await process_frame
	var cx: float = -94000.0
	var cz: float = 170800.0
	w.center = Vector2(cx, cz)
	w.recentre(true)
	for i in range(120):
		await process_frame
	var h: float = w.ring_height_at(cx, cz)
	var gh: float = w.ground_height(cx, cz)
	print("RT_PROBE center_y ring=", h, " analytic=", gh, " sea=", w.sea)
	print("RT_PROBE depth_rings=", w._depth_rings.keys())
	quit()
