class_name CoverageField
extends RefCounted
const ToonStyle := preload("res://scripts/ToonStyle.gd")
## 统一覆盖场（第 1 步：纯函数、零接入）。
##
## 输入只有 (world_gx, world_gz, seed)，其中 gx/gz 是 8m 绝对世界格索引。
## 不读玩家位置、不读相机、不读任何相对中心坐标、不读流式环带状态。
## 输出：grass_density / woody_prob / shrub_prob / rock_prob / tint / phase。
##
## 派生来源：
##   - TerrainKernel.sample() 的温湿、群系权重、坡度、海洋 mask、海拔；
##   - 260/85m 大尺度草场噪声沿用现有 _grass_cover 的门控（0.34 / 0.16），
##     保证切解析配额时草海整体覆盖量级不降。
## 四类做互斥仲裁：四类权重归一到和为 1，单次放置只能命中其中一类；
## grass_density 同时作为草海解析配额的覆盖率（MAX_PER_CELL=1600）。

const CELL_M: float = 8.0
const MAX_PER_CELL: int = 1600
const STEPS: Array[int] = [1, 2, 10, 30]
const COVER_BIG_M: float = 260.0
const COVER_MID_M: float = 85.0
## 与 ToonStyle / 地表草皮 / P5 草场共用同一套覆盖参数（铁律）。
## 用同 seed 的 _build_density_grid 实测标定，保证解析配额不降可见密度。
const DENSITY_GAIN: float = 0.70


## 世界格索引 -> 格中心世界坐标（米）。只能从这里进入，禁止传相对中心坐标。
static func world_center(gx: int, gz: int) -> Vector2:
	return Vector2((float(gx) + 0.5) * CELL_M, (float(gz) + 0.5) * CELL_M)


static func sample(world_gx: int, world_gz: int, seed: int) -> Dictionary:
	var wpos: Vector2 = world_center(world_gx, world_gz)
	var wx: float = wpos.x
	var wz: float = wpos.y
	# TerrainKernel 的坐标单位是 4m/格；sample() 本身是纯函数。
	var s: Dictionary = TerrainKernel.sample(seed, wx / TerrainKernel.CELL_M,
			wz / TerrainKernel.CELL_M)
	var ocean: bool = bool(s.get("ocean", false))
	var temp: float = clampf(float(s.get("temp", 0.5)), 0.0, 1.0)
	var moist: float = clampf(float(s.get("moist", 0.5)), 0.0, 1.0)
	var slope01: float = clampf(float(s.get("slope01", 0.0)), 0.0, 1.0)
	var h: float = float(s.get("h", 0.0))
	var weights: Dictionary = s.get("weights", {})
	var wg: float = clampf(float(weights.get("grass", 0.0)), 0.0, 1.0)
	var wf: float = clampf(float(weights.get("forest", 0.0)), 0.0, 1.0)
	var wd: float = clampf(float(weights.get("desert", 0.0)), 0.0, 1.0)
	var wr: float = clampf(float(weights.get("rock", 0.0)), 0.0, 1.0)
	var wsnow: float = clampf(float(weights.get("snow", 0.0)), 0.0, 1.0)

	# 大尺度覆盖噪声：与现有 _grass_cover 同一公式，避免切配额时草海面积突变。
	var big: float = TerrainKernel.value_noise(wx / COVER_BIG_M, wz / COVER_BIG_M, seed + 1201)
	var mid: float = TerrainKernel.value_noise(wx / COVER_MID_M, wz / COVER_MID_M, seed + 1202)
	var d: float = big * 0.72 + mid * 0.28
	var bias: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_cover_bias", 0.34))
	var width: float = float(ToonStyle.SHADER_PARAMS.get("grass_field_cover_width", 0.16))
	var t: float = clampf((d - bias) / maxf(width, 0.001), 0.0, 1.0)
	var cover: float = t * t * (3.0 - 2.0 * t)

	# 气候/坡度/海拔因子由 TerrainKernel.sample 派生，替代旧的逐点 traits 采样。
	var climate: float = clampf(0.72 + 0.28 * moist / maxf(0.35, temp), 0.55, 1.25)
	var slope_cut: float = 1.0 - TerrainKernel.ss((slope01 - 0.14) / 0.30)
	var high_cut: float = 1.0 - TerrainKernel.ss((h - 760.0) / 420.0)
	var low_boost: float = 0.72 + 0.28 * TerrainKernel.ss(h / 60.0)
	# 群系调制只在 [0.85, 1.15] 内微调，避免把现有草海覆盖整体压低。
	var biome_gain: float = clampf(0.85 + 0.30 * (wg + wf * 0.8), 0.85, 1.15)
	# 海岸排除：h 只按 kernel 高度看（sea=0）：海面以下与沙滩带（beach_height 内）不长草，
	# 向上 beach_fade 过渡到正常草海密度；内陆（h > beach_height + beach_fade）值逐位不变。
	var beach_h: float = float(ToonStyle.SHADER_PARAMS.get("beach_height", 4.0))
	var beach_fade: float = maxf(float(ToonStyle.SHADER_PARAMS.get("beach_fade", 1.8)), 0.01)
	var shore: float = clampf((h - beach_h) / beach_fade, 0.0, 1.0)
	shore = shore * shore * (3.0 - 2.0 * shore)
	var grass_density: float = 0.0
	if not ocean and shore > 0.0:
		grass_density = clampf(cover * climate * slope_cut * high_cut * low_boost
				* biome_gain * DENSITY_GAIN * shore, 0.0, 1.0)

	# 互斥仲裁：草 / 木本 / 灌木 / 岩石权重归一到和为 1。
	# 海洋 mask 直接清零；雪线以上让岩石/木本退场，坡度给岩石加权。
	var a_grass: float = grass_density * (0.55 + 0.45 * wg)
	var a_woody: float = (wf * (0.45 + 0.55 * moist) + wd * 0.25) * (1.0 - wsnow)
	var a_shrub: float = wg * (0.55 + 0.45 * (1.0 - moist)) + wd * 0.35
	var a_rock: float = wr + slope01 * 0.9 + wsnow * 0.6
	var total: float = a_grass + a_woody + a_shrub + a_rock
	var woody_prob: float = 0.0
	var shrub_prob: float = 0.0
	var rock_prob: float = 0.0
	if not ocean and shore > 0.0 and total > 0.0001:
		woody_prob = clampf(a_woody / total, 0.0, 1.0)
		shrub_prob = clampf(a_shrub / total, 0.0, 1.0)
		rock_prob = clampf(a_rock / total, 0.0, 1.0)

	var tint: float = TerrainKernel.hash2(world_gx, world_gz, seed + 2101)
	var phase: float = TerrainKernel.hash2(world_gx, world_gz, seed + 2102) * TAU
	return {
		"grass_density": grass_density,
		"woody_prob": woody_prob,
		"shrub_prob": shrub_prob,
		"rock_prob": rock_prob,
		"tint": tint,
		"phase": phase,
	}


## 稳定签名：仅用于回归对照，不参与生成。
static func signature(world_gx: int, world_gz: int, seed: int) -> String:
	var c: Dictionary = sample(world_gx, world_gz, seed)
	return "%d,%d|%.5f|%.5f|%.5f|%.5f|%.5f|%.5f" % [
		world_gx, world_gz,
		float(c["grass_density"]), float(c["woody_prob"]),
		float(c["shrub_prob"]), float(c["rock_prob"]),
		float(c["tint"]), float(c["phase"])]
