extends SceneTree
## 任务 3 风场断言（无头）：镜像 grass_wind.gdshader 的数学，逐条核验铁律/避坑。
## 用法：Godot --headless --path . --script res://tools/verify_grass_wind.gd

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/grass_wind"
const SHADER := "res://shaders/grass_wind.gdshader"

var _lines: Array[String] = []
var _fails: Array[String] = []

# 与 shader 完全一致的常量
const WIND_STRENGTH := 0.44
const GUST_WAVELENGTH := 15.0
const GUST_SPEED := 1.6
const GUST_STRENGTH := 0.78
const GUST_DIR_VARIANCE := 0.55
const JITTER_SPEED := 15.0
const JITTER_STRENGTH := 0.30
const STIFFNESS := 0.16
const HEIGHT := 1.2
const TAU := 6.28318530718


func _check(ok: bool, label: String, detail: String) -> void:
	_lines.append(("PASS " if ok else "FAIL ") + label + " : " + detail)
	if not ok:
		_fails.append(label)


func fractf(x: float) -> float:
	return x - floorf(x)


func hash21(p: Vector2) -> float:
	var q: Vector2 = Vector2(fractf(p.x * 123.34), fractf(p.y * 456.21))
	q += Vector2(q.dot(q + Vector2(45.32, 45.32)), q.dot(q + Vector2(45.32, 45.32)))
	return fractf(q.x * q.y)


func noise2(p: Vector2) -> float:
	var i: Vector2 = Vector2(floorf(p.x), floorf(p.y))
	var f: Vector2 = Vector2(fractf(p.x), fractf(p.y))
	var u: Vector2 = f * f * (Vector2(3.0, 3.0) - 2.0 * f)
	var a: float = hash21(i)
	var b: float = hash21(i + Vector2(1.0, 0.0))
	var c: float = hash21(i + Vector2(0.0, 1.0))
	var d: float = hash21(i + Vector2(1.0, 1.0))
	return lerpf(lerpf(a, b, u.x), lerpf(c, d, u.x), u.y)


func fbm(p0: Vector2) -> float:
	var p: Vector2 = p0
	var v: float = 0.0
	var a: float = 0.5
	var rot := Basis(Vector3(0.80, 0.60, 0.0), Vector3(-0.60, 0.80, 0.0), Vector3.ZERO)
	for i in range(4):
		v += a * noise2(p)
		var q: Vector3 = rot * Vector3(p.x, p.y, 0.0)
		p = Vector2(q.x, q.y) * 2.02
		a *= 0.5
	return v


func smoothstepf(a: float, b: float, x: float) -> float:
	var t: float = clampf((x - a) / (b - a), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)


## 返回某株草在 t 高度、某时刻的顺风向弯曲位移（米）。
func bend_at(origin: Vector2, t: float, time: float, phase: float, enabled: float) -> float:
	var wd: Vector2 = Vector2(0.82, 0.55).normalized()
	var gwind: Vector2 = -wd
	var gust_uv: Vector2 = origin / GUST_WAVELENGTH - gwind * (time * GUST_SPEED / GUST_WAVELENGTH)
	var gust: float = fbm(gust_uv + Vector2(11.3, 7.1))
	var gust01: float = smoothstepf(0.22, 0.62, gust)
	var jitter: float = sin(time * JITTER_SPEED + phase * TAU)
	var jitter01: float = 0.5 + 0.5 * jitter
	var bend: float = WIND_STRENGTH * enabled \
		* lerpf(1.0 - GUST_STRENGTH, 1.0, gust01) \
		* lerpf(1.0 - JITTER_STRENGTH, 1.0, jitter01)
	var it: float = 1.0 - t
	var bez: float = 3.0 * it * it * t * STIFFNESS + 3.0 * it * t * t + t * t * t
	var weight: float = bez * pow(t, 1.4)
	return bend * weight


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)

	# shader 资源能加载 + render_mode 文本正确
	var sh: Shader = load(SHADER) as Shader
	_check(sh != null, "shader_loads", SHADER)
	var f: FileAccess = FileAccess.open(SHADER, FileAccess.READ)
	var src: String = f.get_as_text()
	f.close()
	_check(src.contains("render_mode cull_disabled, depth_prepass_alpha"),
		"render_mode", "cull_disabled + depth_prepass_alpha（含 shadow/depth pass）")

	# 避坑 1：wind_direction 零向量兜底
	_check(src.contains("dot(wd, wd) < 0.0001"), "zero_wind_guard", "着色器含零向量兜底")

	# 避坑 3：相位来自世界坐标 hash，不用 INSTANCE_ID（去掉注释行再查，避免注释误伤）
	var code: String = ""
	for ln: String in src.split("\n"):
		var trimmed: String = ln.strip_edges()
		if not trimmed.begins_with("//"):
			code += ln + "\n"
	# P10：GPU 常驻档用 INSTANCE_ID 仅作（格偏移, 格内槽位 k）索引，相位不得直接取实例序号：
	# 非 GPU 档读烘焙在 INSTANCE_CUSTOM.r 的世界格 hash；GPU 档由世界格 hash 现算。
	var id_phase: bool = false
	for ln: String in code.split("\n"):
		var l: String = ln.strip_edges()
		if l.contains("phase") and l.contains("INSTANCE_ID"):
			id_phase = true
	_check(not id_phase, "no_instance_id", "相位未直接使用 INSTANCE_ID（GPU 档只用它做槽位索引）")
	_check(code.contains("float phase = phase_r * TAU;") \
			and code.contains("float phase_r = INSTANCE_CUSTOM.r;") \
			and code.contains("phase_r = gpu_hash2(kx + 5, kz * 13, gpu_seed + 25)"),
			"world_hash_phase", "相位来自烘焙的世界格 hash（GPU 档按世界格 hash 现算）")

	# 避坑 4：位移写在 vertex() 中（shadow pass 自动同步），无 AT_LIGHT_PASS 排除
	_check(src.find("VERTEX += (vec4(wind_world") > src.find("void vertex()"),
		"displacement_in_vertex", "位移在 vertex()，shadow/depth pass 同步")
	_check(not src.contains("AT_LIGHT_PASS"), "no_lightpass_guard", "未用 AT_LIGHT_PASS 排除阴影")

	# 避坑 2：pow(UV.y,1.4) 权重 + 根部不动
	_check(src.contains("pow(t, 1.4)"), "height_weight", "位移乘 pow(UV.y,1.4)")

	# 铁律：不降密度（shader 不碰 instance_count / visible_instance_count）
	_check(not src.contains("instance_count"), "no_density_change", "shader 未改密度")

	# 数值：根部位移恒为 0
	var root_max: float = 0.0
	var tip_min: float = 1e9
	var tip_max: float = 0.0
	var phases: Array[float] = [0.12, 0.55, 0.87]
	var origins: Array[Vector2] = [Vector2(0, 0), Vector2(17, -9), Vector2(-31, 23)]
	for o in origins:
		for ph in phases:
			for k in range(0, 200):
				var tm: float = float(k) * 0.05
				root_max = maxf(root_max, absf(bend_at(o, 0.0, tm, ph, 1.0)))
				var tip: float = bend_at(o, 1.0, tm, ph, 1.0)
				tip_min = minf(tip_min, tip)
				tip_max = maxf(tip_max, tip)
	_check(root_max < 1e-6, "root_fixed", "根部最大位移=%.9f m" % root_max)
	_check(tip_min >= -1e-6, "tip_never_reverse", "尖端最小位移=%.4f m（≥0，只倒下回摆）" % tip_min)
	var ratio: float = tip_max / HEIGHT
	_check(ratio >= 0.25, "tip_swing_25pct",
		"尖端最大摆幅=%.4f m / 株高 %.2f m = %.1f%%" % [tip_max, HEIGHT, ratio * 100.0])

	# 关风：完全静止
	var off_max: float = 0.0
	for o in origins:
		for k in range(0, 100):
			off_max = maxf(off_max, absf(bend_at(o, 1.0, float(k) * 0.07, 0.5, 0.0)))
	_check(off_max < 1e-6, "wind_off_static", "wind_enabled=0 最大位移=%.9f m" % off_max)

	# 阵风连片：对时间求平均，近邻(0.4m)的差 < 远距(15m)的差 ⇒ 可见波前
	var near_sum: float = 0.0
	var far_sum: float = 0.0
	var ns: int = 0
	for k in range(0, 80):
		var tm: float = float(k) * 0.25
		var b0: float = bend_at(Vector2(4, 7), 1.0, tm, 0.5, 1.0)
		near_sum += absf(b0 - bend_at(Vector2(4.4, 7), 1.0, tm, 0.5, 1.0))
		far_sum += absf(b0 - bend_at(Vector2(4, 19), 1.0, tm, 0.5, 1.0))
		ns += 1
	var near: float = near_sum / float(ns)
	var far: float = far_sum / float(ns)
	_check(near < far, "gust_coherence", "近邻均差 %.4f < 远距均差 %.4f（波前可辨）" % [near, far])

	# 抖动去同步：同位置不同相位在同帧的位移不同
	var p0: float = bend_at(Vector2(5, 5), 1.0, 2.0, 0.1, 1.0)
	var p1: float = bend_at(Vector2(5, 5), 1.0, 2.0, 0.6, 1.0)
	_check(absf(p0 - p1) > 0.01, "jitter_desync", "邻株异相位移差 %.4f m" % absf(p0 - p1))

	# 波前推进：同一株在 t 时刻与 t+Δ 位移变化（草浪在动）
	var w0: float = bend_at(Vector2(8, -4), 1.0, 0.0, 0.3, 1.0)
	var w1: float = bend_at(Vector2(8, -4), 1.0, 0.6, 0.3, 1.0)
	_check(absf(w1 - w0) > 0.01, "wave_advances", "0.6s 内位移变化 %.4f m" % absf(w1 - w0))

	# 写入报告
	_lines.append("INFO tip_swing_max_m=%.4f ratio=%.1f%%" % [tip_max, ratio * 100.0])
	_lines.append("INFO wind_strength=%.3f gust_wavelength=%.1f jitter_speed=%.1f" % [WIND_STRENGTH, GUST_WAVELENGTH, JITTER_SPEED])
	_lines.append("SUMMARY %d checks %d fail" % [_lines.filter(func(s): return s.begins_with("PASS") or s.begins_with("FAIL")).size(), _fails.size()])
	for ln: String in _lines:
		print("WIND ", ln)
	var fp: FileAccess = FileAccess.open(OUT + "/wind_report.txt", FileAccess.WRITE)
	if fp != null:
		for ln: String in _lines:
			fp.store_string(ln + "\n")
		fp.close()
	print("WIND VERIFY ", "OK" if _fails.is_empty() else ("FAILED: " + str(_fails)))
	quit(0 if _fails.is_empty() else 1)
