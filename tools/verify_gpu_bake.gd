extends SceneTree
## GPU 烘焙正确性回归（需显示模式；headless 无 RenderingDevice 时跳过）。
## 专门守住两个曾经导致地形整环掉到 0m 的回归：
##  1) 未提交 job（frame==-1）被误判为已完成；
##  2) buffer_get_data() 前未 sync，读到未计算的空缓冲。
## 这两个 bug 都会让 P0 环高度全 0，与邻环形成数百米断崖。

var _fails: int = 0

func _check(ok: bool, name: String, detail: String) -> void:
	if ok:
		print("PASS ", name, " : ", detail)
	else:
		_fails += 1
		print("FAIL ", name, " : ", detail)

func _initialize() -> void:
	if DisplayServer.get_name() == "headless":
		print("SKIP gpu_bake : headless 无 RenderingDevice，CPU 回退路径由其他工具覆盖")
		quit()
		return
	var p: Dictionary = TerrainParams.params_for("default_v33")
	var sea: float = TerrainParams.sea_for("default_v33")
	var isl: Variant = TerrainParams.island_cfg("default_v33")
	var s: int = 1
	var cx: float = -94005.0
	var cz: float = 170797.5
	var e: Array = TerrainKernel.evaluate(s, cx / TerrainKernel.CELL_M,
			cz / TerrainKernel.CELL_M, p)
	var mask: float = TerrainParams.mask_at(s, cx / TerrainKernel.CELL_M,
			cz / TerrainKernel.CELL_M, "default_v33", p)
	var cpu: float = TerrainParams.shape_base(float(e[0]), mask, sea)
	for cfg: Array in [[33, 22.5], [17, 180.0], [9, 22.5]]:
		var n: int = int(cfg[0])
		var step: float = float(cfg[1])
		var gd: Variant = TerrainGPUBaker.bake(s, p, cx, cz, step, n, 22.5, sea, isl)
		_check(gd != null, "bake_n%d" % n, "GPU 烘焙返回值非空")
		if gd == null:
			continue
		var h: PackedFloat32Array = (gd as Dictionary).get("h", PackedFloat32Array())
		_check(h.size() == n * n, "size_n%d" % n, "高度数组 %d" % h.size())
		var lo: float = INF
		var hi: float = -INF
		for v in h:
			lo = minf(lo, float(v))
			hi = maxf(hi, float(v))
		var center_h: float = float(h[n / 2 * n + n / 2])
		_check(absf(center_h - cpu) < 1.0, "value_n%d" % n,
				"中心高度 gpu=%.3f cpu=%.3f" % [center_h, cpu])
		_check(hi > cpu + 1.0 and lo < hi and lo > -2000.0,
				"variation_n%d" % n, "高度范围 %.1f..%.1f（非全 0）" % [lo, hi])
	print("GPUBAKE_VERIFY fail=", _fails, " []")
	quit()
