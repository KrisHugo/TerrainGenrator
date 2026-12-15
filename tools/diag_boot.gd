extends SceneTree
## 冷启动前若干秒的逐帧帧时间（只读诊断，不改生成逻辑）。
## 回答：刚进游戏那几秒到底有多卡、卡在哪个阶段（地形环生成 / 草层重建 / 装饰与草场 / 稳定）。
## 用法：Godot --path . --resolution 1280x720 --script res://tools/diag_boot.gd -- --run=12 --tag=boot
##
## 输出：
##   BOOT_SEC t=.. frames=.. fps=.. p50=.. p95=.. max=.. state=..
##   BOOT_SPIKE t=.. dt=.. state=..
##   BOOT_DONE ...

var _main: Node
var _world
var _player
var _scatter
var _t0_us: int = 0
var _last_us: int = 0
var _run_ms: int = 12000
var _tag: String = "boot"
var _done: bool = false

var _all: Array = []
var _bucket: Array = [0, 0, 0, 0, 0]
var _sec_n: int = 0
var _sec_last_us: int = 0
var _last_sec: int = 0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--run="):
			_run_ms = int(float(a.trim_prefix("--run=")) * 1000.0)
		elif a.begins_with("--tag="):
			_tag = a.trim_prefix("--tag=")
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	_main = (load("res://Main.tscn") as PackedScene).instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")


func _state() -> String:
	var busy_rings: int = 0
	for r: Dictionary in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			busy_rings += 1
	var s: String = "rings_busy=%d" % busy_rings
	if _scatter == null or not is_instance_valid(_scatter):
		s += " scatter=null"
	else:
		s += " phase=%d busy=%d total=%d near=%d" % [
			int(_scatter.get("_phase")), int(1 if bool(_scatter.get("_busy")) else 0),
			int(_scatter.get("_total")), int(_scatter.get("_near_write"))]
	return s


func _process(_delta: float) -> bool:
	if _done:
		return true
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	var now: int = Time.get_ticks_usec()
	if _t0_us == 0:
		_t0_us = now
		_last_us = now
		_sec_last_us = now
		print("BOOT_START %s" % _state())
		return false
	var dt_ms: float = float(now - _last_us) / 1000.0
	_last_us = now
	_all.append(dt_ms)
	if dt_ms < 20.0:
		_bucket[0] += 1
	elif dt_ms < 33.0:
		_bucket[1] += 1
	elif dt_ms < 66.0:
		_bucket[2] += 1
	elif dt_ms < 150.0:
		_bucket[3] += 1
	else:
		_bucket[4] += 1
	if dt_ms > 40.0:
		print("BOOT_SPIKE t=%.2f dt=%.1f %s" % [float(now - _t0_us) / 1000000.0, dt_ms, _state()])
	var elapsed_ms: float = float(now - _t0_us) / 1000.0
	var sec: int = int(elapsed_ms / 1000.0)
	if sec > _last_sec:
		_last_sec = sec
		var n: int = _all.size()
		var cnt: int = n - _sec_n
		if cnt > 0:
			var part: Array = _all.slice(_sec_n)
			_sec_n = n
			var s: Array = part.duplicate()
			s.sort()
			var p50: float = float(s[int(floor(0.5 * float(cnt - 1)))])
			var p95: float = float(s[int(floor(0.95 * float(cnt - 1)))])
			var mx: float = float(s[cnt - 1])
			var dt_sec: float = float(now - _sec_last_us) / 1000000.0
			print("BOOT_SEC t=%d frames=%d fps=%.1f p50=%.1f p95=%.1f max=%.1f %s" % [
				sec, cnt, float(cnt) / maxf(dt_sec, 0.001), p50, p95, mx, _state()])
		_sec_last_us = now
	if now - _t0_us >= _run_ms * 1000:
		_emit_final(elapsed_ms)
		_done = true
		return true
	return false


func _emit_final(elapsed_ms: float) -> void:
	var n: int = _all.size()
	var s: Array = _all.duplicate()
	s.sort()
	print("BOOT_DONE tag=%s n=%d elapsed=%.2fs fps_avg=%.1f p50=%.1f p90=%.1f p99=%.1f max=%.1f buckets <20:%d 20-33:%d 33-66:%d 66-150:%d >150:%d" % [
		_tag, n, elapsed_ms / 1000.0, 1000.0 * float(n) / maxf(elapsed_ms, 1.0),
		float(s[int(floor(0.5 * float(n - 1)))]),
		float(s[int(floor(0.9 * float(n - 1)))]),
		float(s[int(floor(0.99 * float(n - 1)))]),
		float(s[n - 1]),
		_bucket[0], _bucket[1], _bucket[2], _bucket[3], _bucket[4]])
