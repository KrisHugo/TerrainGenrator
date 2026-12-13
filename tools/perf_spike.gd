extends SceneTree
## P1-4 运动态尖峰测量（正式工具）。
## 沿固定路线以冲刺速度移动 10 秒，逐帧记录墙钟帧时，输出 p50/p95/max，
## 并标记每次跨吸附格（recentre 换中心）事件，作为 P1 改动的对照基线。
## 与 perf_headroom.gd（静态稳态）互补：这里抓的是走路时的周期性冻结尖峰。
##
## 用法：Godot --path . --script res://tools/perf_spike.gd --resolution 1920x1080
## 说明：有显示模式跑才有意义（无头下 GPU 位移回退 CPU、渲染时钟不真实）。

const OUT := "E:/GodotProjects/TerrainGenrator/baseline/spike.txt"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const RUN_SECONDS: float = 10.0
const WARMUP_FRAMES: int = 60          # 摆位后预热，不采样本
const SPRINT_SPEED: float = 42.0       # 与 FirstPersonController.sprint_speed 一致
const HEADINGS: Array = [deg_to_rad(23.0), deg_to_rad(71.0)]

var _main: Node
var _player
var _world
var _frames: Array = []                # 每个元素是 [dt_ms, crossed]
var _cross_marks: Array = []           # 跨格事件所在的样本序号
var _prev_center: Vector2 = Vector2(NAN, NAN)
var _t_prev: int = 0
var _warmup: int = 0
var _elapsed: float = 0.0
var _leg: int = 0
var _pos: Vector3 = Vector3.ZERO
var _done: bool = false


func _initialize() -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_player = _main.get_node("Player")
	_world = _main.get_node("TerrainWorld")
	_player.set("_yaw", HEADINGS[0])


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0:
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_pos = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)
	_prev_center = Vector2(_world._center_committed)


func _record() -> void:
	var dts: Array = []
	var crossed: Array = []
	for e in _frames:
		dts.append(float(e[0]))
		crossed.append(bool(e[1]))
	var sorted: Array = dts.duplicate()
	sorted.sort()
	var n: int = sorted.size()
	if n < 30:
		push_warning("样本不足: %d" % n)
		return
	var p50: float = float(sorted[int(float(n) * 0.50)])
	var p95: float = float(sorted[mini(int(float(n) * 0.95), n - 1)])
	var p99: float = float(sorted[mini(int(float(n) * 0.99), n - 1)])
	var mx: float = float(sorted[n - 1])
	var mean: float = 0.0
	for d in dts:
		mean += d
	mean /= float(n)
	# 跨格帧 vs 平稳帧分开统计。
	var cross_dts: Array = []
	var calm_dts: Array = []
	for i in range(n):
		if crossed[i]:
			cross_dts.append(dts[i])
		else:
			calm_dts.append(dts[i])
	var cross_mean: float = 0.0
	for d in cross_dts:
		cross_mean += d
	if cross_dts.size() > 0:
		cross_mean /= float(cross_dts.size())
	var calm_sorted: Array = calm_dts.duplicate()
	calm_sorted.sort()
	var calm_p95: float = 0.0
	if calm_sorted.size() > 0:
		calm_p95 = float(calm_sorted[mini(int(float(calm_sorted.size()) * 0.95), calm_sorted.size() - 1)])

	var lines: Array = []
	lines.append("P1-4 运动态尖峰（冲刺 %.0fm/s 沿固定路线 %.0f 秒，vsync 关闭 / max_fps=0）" % [SPRINT_SPEED, RUN_SECONDS])
	lines.append("样本 %d 帧 | 跨吸附格事件 %d 次 | 平均 %.2fms | p50 %.2fms | p95 %.2fms | p99 %.2fms | max %.2fms" % [
		n, _cross_marks.size(), mean, p50, p95, p99, mx])
	lines.append("跨格帧平均 %.2fms（%d 帧） | 非跨格帧 p95 %.2fms（%d 帧）" % [
		cross_mean, cross_dts.size(), calm_p95, calm_dts.size()])
	lines.append("跨格事件样本序号: %s" % str(_cross_marks))
	lines.append("")
	lines.append("判读：跨格帧平均应 < 非跨格 p95 + 2ms；若跨格帧出现 >16.7ms 尖峰，说明 recentre 主线程仍有同步阻塞。")
	var f: FileAccess = FileAccess.open(OUT, FileAccess.WRITE)
	if f != null:
		for ln in lines:
			f.store_string(ln + "\n")
		f.close()
	for ln in lines:
		print("SPIKE ", ln)
	print("SPIKE saved ", OUT)


func _process(delta: float) -> bool:
	if _done:
		return false
	if _warmup < WARMUP_FRAMES or not _rings_ready():
		if _warmup == 0:
			_place()
			_t_prev = Time.get_ticks_usec()
		_warmup += 1
		_t_prev = Time.get_ticks_usec()
		return false

	var now: int = Time.get_ticks_usec()
	var dt: float = float(now - _t_prev) / 1000000.0
	_t_prev = now

	# 沿当前航向推进玩家（用固定速度 × 真实 dt，模拟持续冲刺）。
	# 每 2.5 秒换一次航向，避免走出世界边界 / 让路线覆盖不同地形。
	_elapsed += delta
	var leg_t: int = int(_elapsed / 2.5)
	if leg_t != _leg:
		_leg = leg_t
		_player.set("_yaw", HEADINGS[_leg % HEADINGS.size()])
	var yaw: float = float(_player.get("_yaw"))
	var dir: Vector3 = Vector3(sin(yaw), 0.0, cos(yaw))
	_pos.x += dir.x * SPRINT_SPEED * delta
	_pos.z += dir.z * SPRINT_SPEED * delta
	var gy: float = _world.ground_height(_pos.x, _pos.z)
	_pos.y = maxf(gy, _world.sea) + 1.8
	_player.global_position = _pos
	# 复制控制器的中心写入路径：world.center + recentre 每帧都发生。
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre()

	# 标记本帧是否跨了吸附格（committed 中心变化）。
	var ctr: Vector2 = Vector2(_world._center_committed)
	var crossed: bool = false
	if not is_nan(_prev_center.x) and ctr.distance_to(_prev_center) > 0.5:
		crossed = true
		_cross_marks.append(_frames.size())
	_prev_center = ctr
	_frames.append([dt * 1000.0, crossed])

	if _elapsed >= RUN_SECONDS:
		_done = true
		_record()
		quit()
		return true
	return false
