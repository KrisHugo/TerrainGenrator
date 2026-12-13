extends SceneTree

func _init() -> void:
	var w: TerrainWorld = TerrainWorld.new()
	root.add_child(w)
	w._apply_config()
	var cam: Camera3D = Camera3D.new()
	cam.global_position = Vector3(-94000.0, 360.0, 170800.0)
	root.add_child(cam)
	w.center = Vector2(-94000.0, 170800.0)
	w.recentre(true)
	for i in range(200):
		await process_frame
	print("SCATTER_Y ring=", w.ring_height_at(-94000.0, 170800.0), " analytic=", w.ground_height(-94000.0, 170800.0), " rings=", w._depth_rings.size())
	quit()
