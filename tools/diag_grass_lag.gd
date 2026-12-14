extends SceneTree
## 端到端草地刷新延迟实测（只读，不改任何生成代码）。
##
## 要回答的问题：玩家以速度 v 沿直线跑，到达某个世界位置后，
## 该位置的「清晰草」(tier0 实例已上传) 还要多久才出现？
##
## 口径：
##   t0_lag   = 首次 tier0 上传完成时刻 - 玩家经过该点时刻
##   any_lag  = 首次任意档上传完成时刻 - 玩家经过该点时刻
##   foot_pct = 玩家脚下 8m cell 处于「tier0 已上传」的帧占比
##   ahead_N  = 玩家前方 N 米处 cell 处于 tier0 已上传 的帧占比
##
## 「已上传」判定直接读 GrassScatter 的内部状态：cell 在 _cell_slots 中、
## tier 符合要求、且它的槽位不在该档的 _dirty_set 里（即已 set_instance_*）。
## 不做任何产品侧改动，也不依赖渲染结果，因此 headless 也可跑；
## 但延迟受帧率影响，结论只采信显示模式（--path . --resolution 1280x720）。
##
## 用法：
##   Godot --path . --resolution 1280x720 --script res://tools/diag_grass_lag.gd -- --speed=42
##   Godot --path . --resolution 1280x720 --script res://tools/diag_grass_lag.gd -- --speed=10 --run=30

const OUT_DIR := "E:/GodotProjects/TerrainGenrator/baseline/grass_lag"
const SPAWN := Vector3(-94000.0, 0.0, 170800.0)
const HEADING: float = 0.4014257
const PROBE_START_M: float = 32.0
const PROBE_STEP_M: float = 8.0
const PROBE_COUNT: int = 32
const CHECK_EVERY: int = 2

var _main: Node
var _world
var _player
var _scatter
var _frame: int = 0
var _placed: bool = false
var _started: bool = false
var _done: bool = false
var _pos: Vector3 = Vector3.ZERO
var _dir: Vector3 = Vector3.ZERO
var _speed: float = 42.0
var _radius: float = 0.0   # >0 时覆盖 HighDensityGrass.radius_m，用于测「扩覆盖」代价
var _stop_at: float = -1.0  # >0 时跑到该距离后停下，测「静止补齐」时间
var _stopped_at: float = -1.0
var _recover_ms: int = -1
var _run_ms: int = 30000
var _run_start_ms: int = 0
var _last_tick_ms: int = 0
var _travelled: float = 0.0
var _last_backlog: int = 0

# 每个探测点：{d, cell, t_pass, t0, any, t0_lag, any_lag}
var _probes: Array = []
var _foot_frames: int = 0
var _foot_ready_frames: int = 0
var _ahead_frames: Array = []   # [ahead_m] -> [total, ready]
var _gen_seen: int = -1
var _rebuilds: int = 0
var _backlog_series: Array = []
# 脚下 cell 状态细分：tier 直方图 + 是否在槽位表 + 中心落后格数
var _foot_tier_hist: Dictionary = {}
var _foot_missing: int = 0
var _center_gap: Array = []
var _build_cells_last: int = 0
var _culled_last: int = 0
var _foot_miss_why: Dictionary = {}
var _sig_changes: int = 0
var _last_sig: String = ""
var _after_merge: Array = []
# 进格延迟：玩家脚下换成新 cell 的时刻 -> 该 cell tier0 补齐的时刻。
# 这是「走进去多久才看到草」的人话口径，比埋点更贴近主观感受。
var _foot_cell: Vector2i = Vector2i(99999, 99999)
var _enter_ms: int = 0
var _enter_half_done: bool = false
var _enter_full_done: bool = false
var _enter_lags: Array = []
var _enter_half_lags: Array = []
var _enter_miss: int = 0
var _enter_miss_half: int = 0
# 急件通道开销：每次跨格补脚下这一圈花了多少毫秒、补了几格
var _near_ms_series: Array = []
var _near_builds: Array = []
var _near_fail_last: int = 0
var _near_q: Array = []
var _foot_in_near: int = 0
var _near_center_gap: Array = []


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--speed="):
			_speed = maxf(float(a.trim_prefix("--speed=")), 1.0)
		elif a.begins_with("--run="):
			_run_ms = int(float(a.trim_prefix("--run=")) * 1000.0)
		elif a.begins_with("--radius="):
			_radius = float(a.trim_prefix("--radius="))
		elif a.begins_with("--stop_at="):
			_stop_at = float(a.trim_prefix("--stop_at="))
	_dir = Vector3(sin(HEADING), 0.0, cos(HEADING))
	for ad in [0.0, 8.0, 16.0, 24.0, 32.0, 48.0, 64.0]:
		_ahead_frames.append([ad, 0, 0])
	DirAccess.make_dir_recursive_absolute(OUT_DIR)
	var packed := load("res://Main.tscn") as PackedScene
	_main = packed.instantiate()
	root.add_child(_main)
	_world = _main.get_node("TerrainWorld")
	_player = _main.get_node("Player")
	_player.set("_yaw", HEADING)
	_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
	if _radius > 0.0:
		var hd: Node = _main.get_node_or_null("HighDensityGrass")
		if hd != null:
			hd.set("radius_m", _radius)
		if _scatter != null:
			_scatter.set("radius", _radius)


func _rings_ready() -> bool:
	for r in _world._rings:
		if int(r["task"]) >= 0 or r.get("pending") != null:
			return false
	return true


func _place() -> void:
	var gy: float = _world.ground_height(SPAWN.x, SPAWN.z)
	_pos = Vector3(SPAWN.x, maxf(gy, _world.sea) + 1.8, SPAWN.z)
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre(true)


# --- 状态查询：只读 GrassScatter 内部结构 -------------------------------

func _cell_of(wx: float, wz: float) -> Vector2i:
	var ts: float = float(_scatter.get("tile_size"))
	return Vector2i(floori(wx / ts), floori(wz / ts))


func _cell_ready(cell: Vector2i, want_tier: int) -> bool:
	return _cell_ratio(cell, want_tier) >= 0.999


## 该 cell 指定档位已上传的槽位比例；不在槽位表返回 -1。
func _cell_ratio(cell: Vector2i, want_tier: int) -> float:
	# 近景层（脚下那圈）有自己一套槽位，先问它
	if want_tier <= 0:
		var nr: float = float(_scatter.call("ready_ratio", cell))
		if nr >= 0.0:
			return nr
	var slots: Dictionary = _scatter.get("_cell_slots")
	if not slots.has(cell):
		return -1.0
	var rec: Dictionary = slots[cell]
	var tier: int = int(rec["tier"])
	if want_tier >= 0 and tier != want_tier:
		return 0.0
	if tier < 0:
		return 0.0
	var arr: PackedInt32Array = rec["slots"]
	if arr.is_empty():
		return 0.0
	var marked: Dictionary = (_scatter.get("_dirty_set") as Array)[tier]
	if marked.is_empty():
		return 1.0
	var up: int = 0
	for s: int in arr:
		if not marked.has(s):
			up += 1
	return float(up) / float(arr.size())


func _cell_tier(cell: Vector2i) -> int:
	if (_scatter.get("_near_slots") as Dictionary).has(cell):
		return 0
	var slots: Dictionary = _scatter.get("_cell_slots")
	if not slots.has(cell):
		return -2
	return int((slots[cell] as Dictionary)["tier"])


func _backlog() -> int:
	var d: Array = _scatter.get("_dirty_set")
	var n: int = 0
	for m: Dictionary in d:
		n += m.size()
	return n


func _pct(a: Array, q: float) -> float:
	if a.is_empty():
		return 0.0
	var s: Array = a.duplicate()
	s.sort()
	var i: int = clampi(int(floor(q * float(s.size() - 1))), 0, s.size() - 1)
	return float(s[i])


func _finish() -> void:
	_done = true
	var half_lags: Array = []
	var full_lags: Array = []
	var any_lags: Array = []
	var miss_half: int = 0
	var miss_full: int = 0
	var miss_any: int = 0
	var detail: Array = []
	for p: Dictionary in _probes:
		if float(p["t_pass"]) < 0.0:
			continue   # 没跑到
		var rec: Dictionary = p.duplicate()
		rec["half_lag"] = _lag(p, "half")
		rec["full_lag"] = _lag(p, "full")
		rec["any_lag"] = _lag(p, "any")
		if float(rec["half_lag"]) < 0.0:
			miss_half += 1
		else:
			half_lags.append(float(rec["half_lag"]))
		if float(rec["full_lag"]) < 0.0:
			miss_full += 1
		else:
			full_lags.append(float(rec["full_lag"]))
		if float(rec["any_lag"]) < 0.0:
			miss_any += 1
		else:
			any_lags.append(float(rec["any_lag"]))
		rec["final_tier"] = _cell_tier(p["cell"])
		detail.append(rec)

	var foot_pct: float = 100.0 * float(_foot_ready_frames) / maxf(float(_foot_frames), 1.0)
	var hist_str: String = ""
	for tier in [-2, 0, 1, 2, 3]:
		var c: int = int(_foot_tier_hist.get(tier, 0))
		hist_str += "t%d=%.1f%% " % [tier, 100.0 * float(c) / maxf(float(_foot_frames), 1.0)]
	var ahead_str: String = ""
	for e: Array in _ahead_frames:
		ahead_str += "a%d=%.0f%% " % [int(e[0]), 100.0 * float(e[2]) / maxf(float(e[1]), 1.0)]

	print("LAG speed=%.0f run_s=%.1f travelled=%.0f probes=%d rebuilds=%d frames=%d build_cells=%d culled=%d" % [
		_speed, float(_run_ms) / 1000.0, _travelled, detail.size(), _rebuilds, _frame,
		_build_cells_last, _culled_last])
	print("LAG_HALF n=%d miss=%d p50=%.3f p75=%.3f p90=%.3f p95=%.3f max=%.3f mean=%.3f metres_p50=%.1f" % [
		half_lags.size(), miss_half, _pct(half_lags, 0.5), _pct(half_lags, 0.75), _pct(half_lags, 0.9),
		_pct(half_lags, 0.95), _pct(half_lags, 1.0),
		_sum(half_lags) / maxf(float(half_lags.size()), 1.0),
		_pct(half_lags, 0.5) * _speed])
	print("LAG_FULL n=%d miss=%d p50=%.3f p90=%.3f max=%.3f" % [
		full_lags.size(), miss_full, _pct(full_lags, 0.5), _pct(full_lags, 0.9), _pct(full_lags, 1.0)])
	print("LAG_ANY n=%d miss=%d p50=%.3f p90=%.3f max=%.3f" % [
		any_lags.size(), miss_any, _pct(any_lags, 0.5), _pct(any_lags, 0.9), _pct(any_lags, 1.0)])
	print("LAG_FOOT full_ready=%.1f%% missing=%d %s" % [
		foot_pct, _foot_missing, hist_str])
	# 人话口径：走进一格后，草多久出齐 / 多久出半量；没出齐就离开的记为 miss。
	print("LAG_ENTER full n=%d miss=%d p50=%.3f p90=%.3f max=%.3f | half n=%d miss=%d p50=%.3f p90=%.3f" % [
		_enter_lags.size(), _enter_miss, _pct(_enter_lags, 0.5), _pct(_enter_lags, 0.9),
		_pct(_enter_lags, 1.0), _enter_half_lags.size(), _enter_miss_half,
		_pct(_enter_half_lags, 0.5), _pct(_enter_half_lags, 0.9)])
	print("LAG_MISSWHY %s" % str(_foot_miss_why))
	print("LAG_FOOTNEAR in_near=%.1f%% centergap_p50=%.1f p95=%.1f max=%.1f cells" % [
		100.0 * float(_foot_in_near) / maxf(float(_foot_frames), 1.0),
		_pct(_near_center_gap, 0.5), _pct(_near_center_gap, 0.95), _pct(_near_center_gap, 1.0)])
	print("LAG_NEAR steps=%d ms_p50=%.2f ms_p95=%.2f max=%.2f | built_p50=%.0f | q_p95=%.0f | fail=%d" % [
		_near_ms_series.size(), _pct(_near_ms_series, 0.5), _pct(_near_ms_series, 0.95),
		_pct(_near_ms_series, 1.0), _pct(_near_builds, 0.5), _pct(_near_q, 0.95),
		_near_fail_last])
	print("LAG_SIG changes=%d last=%s" % [_sig_changes, _last_sig])
	print("LAG_STORE cells_pack=%d cells_slot=%d cache=%d cache_order=%d write=%s free=%s" % [
		(_scatter.get("_cell_pack") as Dictionary).size(),
		(_scatter.get("_cell_slots") as Dictionary).size(),
		(_scatter.get("_cache") as Dictionary).size(),
		(_scatter.get("_cache_order") as Array).size(),
		str(_scatter.get("_tier_write")), str(_free_counts())])
	# 每轮 merge 后的稳态：这才是有意义的「可见槽位是否真的建起来了」
	var sl: Array = []
	var tt: Array = []
	var fz: Array = []
	var fr: Array = []
	var fo: Array = []
	for r: Dictionary in _after_merge:
		sl.append(float(r["slots"]))
		tt.append(float(r["total"]))
		fz.append(float(r["freed"]))
		fr.append(float(r["freed_tier"]))
		fo.append(float(r["freed_out"]))
	print("LAG_POST slots_slot p50=%.0f min=%.0f max=%.0f | total p50=%.0f min=%.0f | freed p50=%.0f (tier %.0f out %.0f) | free_slots p50=%s" % [
		_pct(sl, 0.5), _pct(sl, 0.0), _pct(sl, 1.0),
		_pct(tt, 0.5), _pct(tt, 0.0), _pct(fz, 0.5), _pct(fr, 0.5), _pct(fo, 0.5),
		str(_median_free())])
	# 槽位是否被多个 cell 共用（必须按档分组：四个档位各有自己的槽位命名空间）
	var tot: int = 0
	var dup: int = 0
	var part: Array = []
	for t in range(4):
		var seen: Dictionary = {}
		var d2: int = 0
		var n2: int = 0
		var maxsh: int = 0
		for cell2: Vector2i in (_scatter.get("_cell_slots") as Dictionary).keys():
			var rec3: Dictionary = (_scatter.get("_cell_slots") as Dictionary)[cell2]
			if int(rec3["tier"]) != t:
				continue
			for s2: int in (rec3["slots"] as PackedInt32Array):
				n2 += 1
				if seen.has(s2):
					d2 += 1
					seen[s2] = int(seen[s2]) + 1
					maxsh = maxi(maxsh, int(seen[s2]))
				else:
					seen[s2] = 1
		tot += n2
		dup += d2
		part.append("t%d:n=%d/uniq=%d/dup=%d/max=%d" % [t, n2, seen.size(), d2, maxsh])
	print("LAG_SLOTDUP total=%d dup=%d dup_pct=%.1f | %s" % [
		tot, dup, 100.0 * float(dup) / maxf(float(tot), 1.0), " ".join(part)])
	# 自由栈自身是否含重复 id（重复 append = 释放逻辑在重复归还）
	var fpart: Array = []
	for t in range(4):
		var fs: PackedInt32Array = (_scatter.get("_free_slots") as Array)[t]
		var uniq: Dictionary = {}
		for s3: int in fs:
			uniq[s3] = true
		fpart.append("t%d:size=%d/uniq=%d" % [t, fs.size(), uniq.size()])
	print("LAG_FREEDUP %s" % " ".join(fpart))
	# _cell_pack 里各档包的数量：tier0 是否为 0 决定「清晰草」有没有可能建起来
	var pack_by_tier: Array = [0, 0, 0, 0]
	var cell_pack: Dictionary = _scatter.get("_cell_pack")
	for c3: Vector2i in cell_pack.keys():
		var d3: Dictionary = cell_pack[c3]
		for t in range(4):
			if d3.has(t):
				pack_by_tier[t] = int(pack_by_tier[t]) + 1
	print("LAG_PACKS by_tier=%s build_cells_by_tier=%s" % [
		str(pack_by_tier), str(_build_cells_tier_hist())])
	print("LAG_AHEAD %s" % ahead_str)
	print("LAG_CENTERGAP p50=%.1f p95=%.1f max=%.1f cells" % [
		_pct(_center_gap, 0.5), _pct(_center_gap, 0.95), _pct(_center_gap, 1.0)])
	if _stopped_at >= 0.0:
		print("LAG_RECOVER stopped_at=%.0fm recover_ms=%d" % [_stop_at, _recover_ms])
	print("LAG_BACKLOG start=%d end=%d max=%d" % [
		int(_backlog_series[0]) if not _backlog_series.is_empty() else 0,
		int(_backlog_series[_backlog_series.size() - 1]) if not _backlog_series.is_empty() else 0,
		_maxi(_backlog_series)])

	var f: FileAccess = FileAccess.open("%s/lag_speed%d.txt" % [OUT_DIR, int(_speed)], FileAccess.WRITE)
	if f != null:
		f.store_string("speed=%.1f run_s=%.1f travelled=%.1f rebuilds=%d foot_full_ready_pct=%.2f\n" % [
			_speed, float(_run_ms) / 1000.0, _travelled, _rebuilds, foot_pct])
		f.store_string("foot_hist %s\n" % hist_str)
		f.store_string("enter_full n=%d miss=%d p50=%.3f p90=%.3f max=%.3f | half n=%d miss=%d p50=%.3f p90=%.3f\n" % [
			_enter_lags.size(), _enter_miss, _pct(_enter_lags, 0.5), _pct(_enter_lags, 0.9),
			_pct(_enter_lags, 1.0), _enter_half_lags.size(), _enter_miss_half,
			_pct(_enter_half_lags, 0.5), _pct(_enter_half_lags, 0.9)])
		f.store_string("ahead %s\n" % ahead_str)
		f.store_string("hdr d_m cell_x cell_y t_pass half full any half_lag full_lag any_lag final_tier\n")
		for r: Dictionary in detail:
			f.store_string("%.1f %d %d %.3f %.3f %.3f %.3f %.3f %.3f %.3f %d\n" % [
				float(r["d"]), int((r["cell"] as Vector2i).x), int((r["cell"] as Vector2i).y),
				float(r["t_pass"]), float(r["half"]), float(r["full"]), float(r["any"]),
				float(r["half_lag"]), float(r["full_lag"]), float(r["any_lag"]),
				int(r["final_tier"])])
		f.store_string("backlog %s\n" % str(_backlog_series))
		f.close()
		print("LAG saved %s/lag_speed%d.txt" % [OUT_DIR, int(_speed)])
	quit()


func _lag(p: Dictionary, key: String) -> float:
	if float(p[key]) < 0.0:
		return -1.0
	return float(p[key]) - float(p["t_pass"])


func _free_counts() -> Array:
	var out: Array = []
	for a: PackedInt32Array in (_scatter.get("_free_slots") as Array):
		out.append(a.size())
	return out


func _median_free() -> Array:
	var cols: Array = [[], [], [], []]
	for r: Dictionary in _after_merge:
		var fr: Array = r["free"]
		for t in range(4):
			cols[t].append(float(fr[t]))
	var out: Array = []
	for t in range(4):
		out.append(int(_pct(cols[t], 0.5)))
	return out


## 用当前 _center 重算 _build_cells 的档位分布（只读；_desired 已被清空，只能重算）
func _build_cells_tier_hist() -> Array:
	var out: Array = [0, 0, 0, 0]
	var bc: Array = _scatter.get("_build_cells")
	var ctr: Vector2i = _scatter.get("_center")
	var ts: float = float(_scatter.get("tile_size"))
	var near: float = float(_scatter.get("lod_near"))
	var mid: float = float(_scatter.get("lod_mid"))
	var far: float = float(_scatter.get("lod_far"))
	for cell: Vector2i in bc:
		var gap: float = Vector2(
			float(maxi(absi(cell.x - ctr.x) - 1, 0)),
			float(maxi(absi(cell.y - ctr.y) - 1, 0))).length() * ts
		var t: int = 0 if gap <= near else (1 if gap <= mid else (2 if gap <= far else 3))
		out[t] = int(out[t]) + 1
	return out


func _sum(a: Array) -> float:
	var s: float = 0.0
	for v: float in a:
		s += v
	return s


func _maxi(a: Array) -> int:
	var m: int = 0
	for v: int in a:
		if v > m:
			m = v
	return m


func _process(_delta: float) -> bool:
	if _done:
		return false
	_frame += 1
	if _scatter == null or not is_instance_valid(_scatter):
		_scatter = _main.get_node_or_null("HighDensityGrass/GrassScatterHighDensity")
		return false

	if not _started:
		if not _placed:
			_place()
			_placed = true
			return false
		if not _rings_ready() or bool(_scatter.get("_busy")) or int(_scatter.get("_total")) <= 0:
			return false
		# 起点脚下也要是清晰的，否则「经过时刻」的定义没有意义。
		if not _cell_ready(_cell_of(_pos.x, _pos.z), 0):
			return false
		_started = true
		_run_start_ms = Time.get_ticks_msec()
		_last_tick_ms = _run_start_ms
		_last_backlog = _backlog()
		_gen_seen = int(_scatter.stats().get("generation", -1))
		for k in range(PROBE_COUNT):
			var d: float = PROBE_START_M + PROBE_STEP_M * float(k)
			var wx: float = _pos.x + _dir.x * d
			var wz: float = _pos.z + _dir.z * d
			_probes.append({
				"d": d, "cell": _cell_of(wx, wz),
				"t_pass": -1.0, "any": -1.0, "half": -1.0, "full": -1.0,
				"w_any": true, "w_half": true, "w_full": true,
			})
		return false

	var now_ms: int = Time.get_ticks_msec()
	var step_s: float = clampf(float(now_ms - _last_tick_ms) / 1000.0, 0.0, 0.5)
	_last_tick_ms = now_ms
	var t_now: float = float(now_ms - _run_start_ms) / 1000.0

	# 推进（--stop_at 之后原地不动，用于测静止补齐）
	if _stop_at > 0.0 and _travelled >= _stop_at:
		if _stopped_at < 0.0:
			_stopped_at = t_now
	elif _stop_at <= 0.0 or _travelled + _speed * step_s <= _stop_at:
		_travelled += _speed * step_s
	else:
		_travelled = _stop_at
	_pos = Vector3(SPAWN.x + _dir.x * _travelled, _pos.y, SPAWN.z + _dir.z * _travelled)
	var gy: float = _world.ground_height(_pos.x, _pos.z)
	_pos.y = maxf(gy, _world.sea) + 1.8
	_player.global_position = _pos
	_world.center = Vector2(_pos.x, _pos.z)
	_world.recentre()

	# 重建计数
	var gen: int = int(_scatter.stats().get("generation", -1))
	if gen != _gen_seen:
		_gen_seen = gen
		_rebuilds += 1
		_backlog_series.append(_backlog())
		var sig: String = str(_scatter.call("_cache_signature"))
		if _last_sig != "" and sig != _last_sig:
			_sig_changes += 1
		_last_sig = sig
		# merge 刚完成的瞬间快照：槽位数 / 可见实例 / 空闲槽位 / 释放量
		var fr: Array = []
		for a: PackedInt32Array in (_scatter.get("_free_slots") as Array):
			fr.append(a.size())
		_after_merge.append({
			"slots": (_scatter.get("_cell_slots") as Dictionary).size(),
			"total": int(_scatter.get("_total")),
			"free": fr,
			"freed": int(_scatter.get("_freed_cells")),
			"freed_tier": int(_scatter.get("_freed_tier")),
			"freed_out": int(_scatter.get("_freed_out")),
			"ms": int(_scatter.get("_last_ms")),
		})

	# 脚下一帧一测（便宜：只查一个 cell）
	_foot_frames += 1
	var foot_cell: Vector2i = _cell_of(_pos.x, _pos.z)
	var foot_ratio: float = _cell_ratio(foot_cell, 0)
	# 进格口径：脚下换 cell 就重新计时；补齐（或半量）就记账。
	if foot_cell != _foot_cell:
		if _foot_cell.x != 99999:
			if not _enter_full_done:
				_enter_miss += 1
			if not _enter_half_done:
				_enter_miss_half += 1
		_foot_cell = foot_cell
		_enter_ms = now_ms
		_enter_half_done = false
		_enter_full_done = false
	if not _enter_full_done and foot_ratio >= 0.999:
		_enter_full_done = true
		_enter_half_done = true
		_enter_lags.append(float(now_ms - _enter_ms) / 1000.0)
		_enter_half_lags.append(float(now_ms - _enter_ms) / 1000.0)
	elif not _enter_half_done and foot_ratio >= 0.5:
		_enter_half_done = true
		_enter_half_lags.append(float(now_ms - _enter_ms) / 1000.0)
	if foot_ratio >= 0.999:
		_foot_ready_frames += 1
		if _stopped_at >= 0.0 and _recover_ms < 0:
			_recover_ms = int((t_now - _stopped_at) * 1000.0)
	if (_scatter.get("_near_cells") as Dictionary).has(foot_cell):
		_foot_in_near += 1
	var nc: Vector2i = _scatter.get("_near_center")
	_near_center_gap.append(float(maxi(absi(foot_cell.x - nc.x), absi(foot_cell.y - nc.y))))
	var ft: int = _cell_tier(foot_cell)
	_foot_tier_hist[ft] = int(_foot_tier_hist.get(ft, 0)) + 1
	if ft == -2:
		_foot_missing += 1

		# 三路定位：这一轮的 _build_cells 里有没有它 / 有没有对应 pack / 槽位够不够
		var key: String = "unknown"
		if not (_scatter.get("_build_cells") as Array).has(foot_cell):
			key = "not_in_build"
		else:
			var tier_e: int = int(_scatter.call("_tier_for", foot_cell))
			var by_tier: Dictionary = (_scatter.get("_cell_pack") as Dictionary).get(foot_cell, {})
			if not by_tier.has(tier_e):
				# 再分：是否进了 work_items / worker 有没有产出 / 产出是否为空
				var req: bool = (_scatter.get("_work_items") as Array).has(foot_cell)
				var got: bool = false
				var got_n: int = -1
				for wout: Array in (_scatter.get("_worker_out") as Array):
					for rec2: Array in wout:
						if (rec2[0] as Vector2i) == foot_cell and int(rec2[1]) == tier_e:
							got = true
							got_n = (rec2[2] as PackedFloat32Array).size() / 16
				if not req:
					key = "np_notreq_t%d" % tier_e
				elif not got:
					key = "np_worker_miss_t%d" % tier_e
				else:
					# worker 产出了包（n>0）却没有进 _cell_pack，或产出为空
					key = ("np_wrote_t%d" if got_n > 0 else "np_empty_t%d") % tier_e
			else:
				key = "alloc_or_merge_t%d" % tier_e
		_foot_miss_why[key] = int(_foot_miss_why.get(key, 0)) + 1
	var ctr: Vector2i = _scatter.get("_center")
	_center_gap.append(float(maxi(absi(foot_cell.x - ctr.x), absi(foot_cell.y - ctr.y))))
	if _frame % 60 == 0:
		_build_cells_last = (_scatter.get("_build_cells") as Array).size()
		_culled_last = int(_scatter.get("_frustum_culled"))
	var nms: float = float(_scatter.get("_near_ms"))
	if nms > 0.0:
		_near_ms_series.append(nms)
		_near_builds.append(float(_scatter.get("_near_built")))
		_near_q.append(float(_scatter.stats().get("near_urgent", 0)))
	_near_fail_last = int(_scatter.get("_near_fail"))
	if _frame % 6 == 0:
		for e: Array in _ahead_frames:
			var ad: float = float(e[0])
			e[1] = int(e[1]) + 1
			if _cell_ready(_cell_of(_pos.x + _dir.x * ad, _pos.z + _dir.z * ad), 0):
				e[2] = int(e[2]) + 1

	# 探测点判定（每 CHECK_EVERY 帧）。三档口径：
	#   half  该点 cell 已上传 ≥50%（用户感知的「草出现了」）
	#   full  100% 上传完成（不再有 pop 补位）
	#   any   任意档 ≥50%（哪怕稀草）
	if _frame % CHECK_EVERY == 0:
		for p: Dictionary in _probes:
			var d: float = float(p["d"])
			if d > _travelled:
				break
			if float(p["t_pass"]) < 0.0:
				p["t_pass"] = t_now
			if not bool(p["w_half"]) and not bool(p["w_full"]) and not bool(p["w_any"]):
				continue
			var cell: Vector2i = p["cell"]
			if bool(p["w_any"]) and _cell_ratio(cell, -1) >= 0.5:
				p["any"] = t_now
				p["w_any"] = false
			var r0: float = _cell_ratio(cell, 0)
			if bool(p["w_half"]) and r0 >= 0.5:
				p["half"] = t_now
				p["w_half"] = false
			if bool(p["w_full"]) and r0 >= 0.999:
				p["full"] = t_now
				p["w_full"] = false
				if float(p["half"]) < 0.0:
					p["half"] = t_now
					p["w_half"] = false
				if float(p["any"]) < 0.0:
					p["any"] = t_now
					p["w_any"] = false
			# 玩家已跑出该 cell 的可见范围（cell 被释放），不再可能补齐
			if d + 24.0 < _travelled:
				p["w_half"] = false
				p["w_full"] = false
				p["w_any"] = false

	if now_ms - _run_start_ms >= _run_ms:
		_finish()
		return true
	return false
