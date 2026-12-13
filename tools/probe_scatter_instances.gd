extends SceneTree

var _n: Node
var _f: int = 0

func _init() -> void:
	var scene: PackedScene = load("res://Main.tscn")
	_n = scene.instantiate()
	root.add_child(_n)

func _process(delta: float) -> bool:
	_f += 1
	if _f < 2200:
		return false
	var hg: Node = _n.get_node_or_null("HighDensityGrass")
	var sc: Node = hg.get_node_or_null("GrassScatterHighDensity") if hg else null
	if sc == null:
		print("SCAT_INST no scatter")
		quit()
		return true
	var stats: Dictionary = sc.call("stats")
	print("SCAT_INST stats=", stats)
	var meshes: Array = sc.get("_mm")
	var w: TerrainWorld = _n.get_node("TerrainWorld")
	for t in range(meshes.size()):
		var mm: MultiMesh = meshes[t]
		if mm.visible_instance_count < 1:
			continue
		for k in range(3):
			var xf: Transform3D = mm.get_instance_transform(k)
			var c: Color = mm.get_instance_custom_data(k)
			var yy: float = w.ring_height_at(xf.origin.x, xf.origin.z)
			print("SCAT_INST tier", t, " k", k, " origin=", xf.origin, " ground=", yy, " dy=", xf.origin.y - yy, " scaleY=", xf.basis.y.length(), " custom=", c)
	print("SCAT_INST cam=", _n.get_node("Player/Camera3D").global_position)
	var mats: Array = sc.get("_mats")
	for t in range(mats.size()):
		var m: ShaderMaterial = mats[t]
		print("SCAT_INST mat", t, " root=", m.get_shader_parameter("root_color"), " tip=", m.get_shader_parameter("tip_color"), " wind_enabled=", m.get_shader_parameter("wind_enabled"))
	var nodes: Array = sc.get("_nodes")
	for t in range(nodes.size()):
		var nd: Node3D = nodes[t]
		print("SCAT_INST node", t, " visible=", nd.visible, " count=", nd.get("multimesh").visible_instance_count)
	quit()
	return true
