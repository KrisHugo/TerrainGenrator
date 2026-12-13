extends SceneTree
## 无头检查 grass_wind.gdshader 能否被 Godot 解析为 Shader 资源并取到参数默认值。
## 真正的 GLSL 编译在窗口渲染时进行（grass_wind_demo.gd），本工具做静态兜底。

const SHADERS := [
	"res://shaders/grass_wind.gdshader",
	"res://shaders/grass_scatter.gdshader",
]

var _fails: int = 0

func _initialize() -> void:
	for path: String in SHADERS:
		var f: FileAccess = FileAccess.open(path, FileAccess.READ)
		if f == null:
			print("COMPILE FAIL open ", path)
			_fails += 1
			continue
		var src: String = f.get_as_text()
		f.close()
		# Godot spatial 不允许重复定义内建常量 / mat2 四浮点构造
		var bad: bool = false
		var re_def := RegEx.new()
		re_def.compile("const\\s+float\\s+(TAU|PI)\\b")
		if re_def.search(src) != null:
			print("COMPILE FAIL redefine builtin in ", path)
			bad = true
		var re_mat := RegEx.new()
		re_mat.compile("mat2\\s*\\(\\s*[+\\-]?[0-9]")
		if re_mat.search(src) != null:
			print("COMPILE FAIL mat2(float,..) in ", path)
			bad = true
		var sh: Shader = load(path) as Shader
		if sh == null:
			print("COMPILE FAIL load shader ", path)
			bad = true
		if bad:
			_fails += 1
		else:
			print("COMPILE PASS ", path, " params=", sh.get_shader_uniform_list().size())
	print("COMPILE VERIFY ", "OK" if _fails == 0 else ("FAILED " + str(_fails)))
	quit(0 if _fails == 0 else 1)
