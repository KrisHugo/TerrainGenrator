class_name ToonStyle
extends RefCounted
## 风格化总控：色板 LUT、主题（昼夜）、太阳/雾/天空参数。
## 设计原则：写实里的"阴影=变暗"在这里改成"阴影=换一套颜色"，
## 所以每个群系都有 亮/中/暗 三个独立设计的颜色（暗部偏冷紫蓝）。
## 美术要调整风格只需改这里的表，不用碰地形/水面着色器。

const BIOMES: Array[String] = ["ocean", "grass", "forest", "desert", "snow", "rock"]
const ROW_SHADOW: int = 0
const ROW_MID: int = 1
const ROW_BRIGHT: int = 2

## 色板行顺序：0=暗部 1=中间调 2=亮部；列顺序 = BIOMES。
const THEMES: Dictionary = {
	"day": {
		"label": "白昼 · 暖阳",
		"pal": [
			["#25355F", "#2E6E93", "#74C6B7"],  # ocean
			["#4A547E", "#6E9B52", "#B8CA70"],  # grass
			["#34456E", "#3F7A50", "#7FAE64"],  # forest
			["#8D7896", "#C6A36A", "#EFD39A"],  # desert
			["#8494C0", "#CFD8E8", "#FFF6DE"],  # snow
			["#565C7E", "#918B88", "#C8BDAE"],  # rock
		],
		# 光向 = SkyLookModel.sample(anchors_for_theme(name)) 的 light_dir（正午 58° / 黄昏 8° / 月 22°）。
		# 静态档的草/地形/装饰/草场与 Sun 灯必须同源，否则 SSS/高光/草影投影方向与真实光照错位。
		"sun_dir": Vector3(0.246329, 0.848048, -0.469187),
		"sun_color": Color(1.0, 0.94, 0.82),
		"sun_energy": 1.0,
		"ambient": Color(0.42, 0.50, 0.66),
		"fog": Color(0.9434, 0.9117, 0.8200),
		"sky_top": Color(0.34, 0.58, 0.82),
		"sky_mid": Color(0.70, 0.84, 0.92),
		"sky_low": Color(0.94, 0.91, 0.82),
		"cloud": Color(0.98, 0.96, 0.90),
		"cloud_dark": Color(0.72, 0.78, 0.86),
		"water_shallow": Color(0.42, 0.82, 0.78),
		"water_mid": Color(0.22, 0.56, 0.72),
		"water_deep": Color(0.17, 0.31, 0.54),
		"foam": Color(0.96, 0.98, 0.92),
		"glitter": Color(1.0, 0.95, 0.72),
	},
	"dusk": {
		"label": "黄昏 · 琥珀",
		"pal": [
			["#2B2C5A", "#6E608C", "#E7A37B"],
			["#514268", "#A78052", "#E8B866"],
			["#332F5C", "#6B6A55", "#C99363"],
			["#7A5670", "#C98C5E", "#F7C987"],
			["#8E7BA8", "#E4B9A6", "#FFE3BC"],
			["#4E4568", "#8F7580", "#D6A990"],
		],
		"sun_dir": Vector3(-0.804904, 0.139173, -0.576853),
		"sun_color": Color(1.0, 0.66, 0.42),
		"sun_energy": 1.05,
		"ambient": Color(0.38, 0.32, 0.52),
		"fog": Color(1.0000, 0.7357, 0.4958),
		"sky_top": Color(0.28, 0.26, 0.56),
		"sky_mid": Color(0.78, 0.44, 0.48),
		"sky_low": Color(1.0, 0.76, 0.52),
		"cloud": Color(1.0, 0.82, 0.68),
		"cloud_dark": Color(0.56, 0.38, 0.56),
		"water_shallow": Color(0.46, 0.72, 0.74),
		"water_mid": Color(0.32, 0.42, 0.68),
		"water_deep": Color(0.22, 0.20, 0.42),
		"foam": Color(1.0, 0.90, 0.80),
		"glitter": Color(1.0, 0.78, 0.46),
	},
	"night": {
		"label": "夜色 · 月蓝",
		"pal": [
			["#101A38", "#1B3E66", "#4E86A8"],
			["#20284C", "#3C5C63", "#7B9A8B"],
			["#182341", "#2C4E52", "#61857A"],
			["#393453", "#6A6270", "#A69A9B"],
			["#3F4C74", "#8796B6", "#D3DEF0"],
			["#252C4A", "#535D70", "#8C99A6"],
		],
		"sun_dir": Vector3(0.430994, 0.374607, -0.820923),
		"sun_color": Color(0.66, 0.78, 1.0),
		"sun_energy": 0.85,
		"ambient": Color(0.20, 0.26, 0.44),
		"fog": Color(0.2594, 0.3217, 0.5018),
		"sky_top": Color(0.05, 0.08, 0.22),
		"sky_mid": Color(0.12, 0.18, 0.38),
		"sky_low": Color(0.24, 0.30, 0.48),
		"cloud": Color(0.52, 0.60, 0.78),
		"cloud_dark": Color(0.18, 0.24, 0.42),
		"water_shallow": Color(0.26, 0.52, 0.64),
		"water_mid": Color(0.16, 0.32, 0.54),
		"water_deep": Color(0.10, 0.16, 0.34),
		"foam": Color(0.80, 0.92, 1.0),
		"glitter": Color(0.90, 0.95, 1.0),
	},
}

const DEFAULT_THEME: String = "day"

## 风场（世界空间）：方向 xz（已归一化）、幅度系数、行波波数。
## 昼夜/天气联动时只需在这里改，装饰物 shader 的风摆会跟着变。
const WIND_DIR: Vector2 = Vector2(0.82, 0.57)
const WIND_STRENGTH: float = 1.0
const WIND_WAVENUM: float = 0.0042  # 约 240m 一个行波周期

## 体积云 / 云影公共参数（天空体积云与地表云影必须逐位同源，否则影子对不上云）。
const CLOUD_BASE: float = 1600.0
const CLOUD_TOP: float = 3000.0
const CLOUD_CLUSTER: float = 0.40
const CLOUD_CLUSTER_SCALE: float = 0.00070
const CLOUD_SCALE: float = 0.0014
const CLOUD_COVERAGE: float = 0.45
const CLOUD_SHADOW_STRENGTH: float = 0.66

## 风格化数值调参总入口（美术调手感只改这里，shader 里的默认值仅为兜底）。
## 与主题相关的颜色/太阳/雾色不在此表——那些在每个 THEMES 里按 LUT 切换。
const SHADER_PARAMS: Dictionary = {
	# 地形：三阶色板
	"band_width": 0.02,         # 色阶过渡带半宽（越小越硬）
	"facet_strength": 0.32,     # 面法向刻面色调强度
	"jitter_strength": 0.075,   # 面片确定性拼色幅度
	"dither_amount": 0.004,     # 半调防色带强度（乘 lod_fade）
	"tint_strength": 0.42,      # 世界空间低频色块强度
	# P0-1 全链路大气透视：地形/水面/草/树石共用同一组色带雾距离。
	# 旧值 900→900000 在 1km 处 f≈1e-6，等于没有雾；现在近端 120m 起、
	# 远端 880m 尽，让远环/远景草原自然融进主题雾色。
	"fog_near": 70.0,
	"fog_far": 620.0,
	# 水面
	"wave_amp": 1.4,            # Gerstner 波起伏幅度
	"depth_half": 1440.0,       # 海底纹理覆盖半径
	# 天空 / 体积云
	"cloud_speed": 0.025,
	"cloud_coverage": 0.45,     # 云量（体积云的覆盖率入口）
	"cloud_shadow_strength": 0.66, # 云影压暗强度（地表/海/草/树石统一）
	# 全屏轮廓
	"outline_strength": 0.55,   # Sobel 线强度
	"outline_ink_r": 0.10,
	"outline_ink_g": 0.12,
	"outline_ink_b": 0.20,
	# P4-A 草地工程包：密度场 / 三层 LOD 淡出 / 阵风
	"grass_density": 1.0,       # 密度场整体倍率（每格候选数 = dens*倍率*2.4 + 抖动）
	"grass_fade_near": 120.0,   # 第 3 片叶开始淡出距离
	"grass_fade_mid": 380.0,    # 第 2 片叶开始淡出距离
	"grass_fade_far": 1100.0,   # 整株塌平消失距离
	"grass_alpha_edge": 0.82,   # 中远景 alpha clip 削叶阈值
	"grass_gust": 0.35,         # 稀疏草装饰的阵风场强度
	# S2 草地层（地形底色，覆盖 L0–L3 草区；300m 外渐隐回基础群系色 L4）
	"grass_ground_strength": 0.92,  # 草色地表混入强度（与草叶同色板）
	"grass_ground_end": 820.0,      # 草地层结束距离（m，延到雾内，减少远景草地/群系色断层）
	"grass_ground_fade": 280.0,     # 结束前渐隐宽度（m，540→820m 草地层渐隐交回 L4 基础群系色）
	"grass_field_step": 2.4,        # 近景草皮格距（米；每个实例是一整块密草）
	"grass_field_radius": 175.0,    # 高密度草丛覆盖半径
	"grass_field_chunk": 87.5,      # 草丛分块尺寸（视锥剔除粒度）
	"grass_field_inner": 125.0,     # 边缘淡出起点（到中心距离）
	"grass_field_cover_bias": 0.28, # 连片覆盖阈值（越低草越多）
	"grass_field_cover_width": 0.16,# 连片边缘软宽度
	"grass_field_blades": 36,       # 每块草皮叶片数（6x6 铺满整格）
	"grass_field_height": 0.68,     # 草叶基准高度（米）
	"grass_field_width": 0.12,      # 草叶半宽（米）
	"grass_field_sway": 0.30,       # 连片草地风摆幅度
	"grass_field_gust": 0.50,       # 连片草地阵风强度
	"grass_field_fade_near": 85.0,  # 外层叶片开始收起
	"grass_field_fade_mid": 150.0,  # 中层叶片开始收起
	"grass_field_fade_far": 175.0,  # 草丛整体消失
	# 斜坡可走性：与 FirstPersonController.floor_max_angle 同源（度）。
	"walkable_angle_deg": 50.0,
	# P9 偶发飓风：多数时间平静，每隔约一分钟来一次压倒式草浪扫过。
	"grass_hurricane_period": 54.0,   # 两次飓风的平均间隔（秒）
	"grass_hurricane_peak": 0.10,     # 峰值窗口占周期比例（~5.4s）
	"grass_hurricane_strength": 2.6,  # 额外弯折量（米，1.2m 草叶 = 压到近地面）
	"grass_hurricane_wavelength": 42.0, # 空间波前宽度（米）
	"grass_hurricane_speed": 26.0,    # 波前推进速度（米/秒）
	# S1 风格化草影（零额外 pass，全在 grass_wind / toon_terrain 片元里）：
	# 1) 草自身两阶丛影（世界低频斑块，随风缓慢漂移）
	"grass_self_shadow_strength": 0.28, # 丛影最大压暗幅度
	"grass_self_shadow_scale": 0.21,    # 丛影世界频率（1/m，约 5m 一簇）
	"grass_self_shadow_sway": 0.42,     # 丛影随风的漂移速度（米/秒 等价）
	# 2) 地面草影（沿 sun_dir 投影的两阶草簇影）+ 3) 近景接触阴影
	"grass_shadow_strength": 0.78,      # 地面草影压暗强度（与 cast_shadow_strength 同配方同深度）
	"grass_shadow_contact": 0.20,       # 草根接触阴影强度（近景一圈）
	"grass_shadow_proj": 1.5,           # 草高×1/tan(太阳高度角) 的投影长度系数
	# S3 真方向光阴影：地形 shadow map 命中处落到与 S1 地面草影同一套冷暗配方；
	# 草叶被真阴影命中时，辐照度按同一线性比例压到冷暗部（乘太阳色/能量，昼夜同步）。
	"cast_shadow_strength": 0.78,       # 地形真阴影强度（0=不压暗 1=完全落到暗部色）
	"grass_shadow_ratio_r": 0.31,       # 草叶影内辐照度比例（线性；≈ 地形 cast_tint 线性深度）
	"grass_shadow_ratio_g": 0.30,
	"grass_shadow_ratio_b": 0.49,
	# 海岸带：海平面以上 beach_height 内铺沙滩色（地形着色器），这段高度不长草/不落地面草影，
	# 草海覆盖场（CoverageField / grass_traits_at / GrassField / 稀疏草）同样以它为海岸排除阈值。
	"beach_height": 4.0,               # 沙滩带顶（高于海平面，米，kernel 高度单位）
	"beach_fade": 1.8,                 # 沙滩→草地过渡宽度（米）
}


## 把风格化数值统一写入一个 ShaderMaterial。
## 只写数值型 uniform；颜色/纹理/太阳/雾色由地形/水面各自的 theme 应用函数负责。
static func apply_params(mat: ShaderMaterial) -> void:
	if mat == null:
		return
	# Godot 4.7 的 ShaderMaterial 没有 has_parameter()；对材质不存在的 uniform
	# 直接 set_shader_parameter 是安全的（静默忽略），故全部直写。
	# 地形两条路径 + 水面 + 草 + 树石共用的数值参数
	for key: String in ["band_width", "facet_strength", "jitter_strength",
			"dither_amount", "tint_strength", "fog_near", "fog_far",
			"wave_amp", "depth_half", "cloud_speed", "cloud_coverage",
			"cloud_shadow_strength"]:
		mat.set_shader_parameter(key, float(SHADER_PARAMS[key]))
	# 云影公共 uniform（与 toon_sky 体积云同一组常量/风场，保证云影落在真实云团下）
	mat.set_shader_parameter("cloud_base", CLOUD_BASE)
	mat.set_shader_parameter("cloud_top", CLOUD_TOP)
	mat.set_shader_parameter("cloud_cluster", CLOUD_CLUSTER)
	mat.set_shader_parameter("cloud_cluster_scale", CLOUD_CLUSTER_SCALE)
	mat.set_shader_parameter("cloud_scale", CLOUD_SCALE)
	mat.set_shader_parameter("cloud_coverage", CLOUD_COVERAGE)
	mat.set_shader_parameter("wind_dir", WIND_DIR)
	mat.set_shader_parameter("wind_speed", WIND_STRENGTH)
	# 全屏轮廓
	mat.set_shader_parameter("strength", float(SHADER_PARAMS["outline_strength"]))
	mat.set_shader_parameter("ink", Color(
		float(SHADER_PARAMS["outline_ink_r"]),
		float(SHADER_PARAMS["outline_ink_g"]),
		float(SHADER_PARAMS["outline_ink_b"])))


## P0-1：把雾色与雾距统一注入一个自定义雾着色器。
## 地形/水面在 sRGB 空间混雾后自行 pow(2.2) 转线性；草/树石用 : source_color
## 在线性空间混，不可再 pow（P8 夜间泛白就是混错色彩空间）。
## apply_params() 已写 fog_near/fog_far，这里只补主题雾色；独立调用也安全。
static func apply_fog(mat: ShaderMaterial, theme_name: String = DEFAULT_THEME) -> void:
	if mat == null:
		return
	mat.set_shader_parameter("fog_color", theme(theme_name).get("fog", Color(0.74, 0.85, 0.91)))
	mat.set_shader_parameter("fog_near", float(SHADER_PARAMS["fog_near"]))
	mat.set_shader_parameter("fog_far", float(SHADER_PARAMS["fog_far"]))


static func theme_names() -> Array:
	return ["day", "dusk", "night"]


## 草地统一色组（sRGB）：L3 地表草层、草海 L0-L2、P5 草场、稀疏草共用，
## 所有消费方都从这里取值，禁止各自再乘不同系数。
static func grass_colors(theme_name: String = DEFAULT_THEME) -> Dictionary:
	return {
		"root": palette_color(theme_name, 1, 1) * 0.72,
		"tip": palette_color(theme_name, 1, 2),
		"dry": palette_color(theme_name, 3, 1),
		"shadow": palette_color(theme_name, 1, 0),
	}


## 昼夜循环的活动主题包：由 Main 在每帧用 SkyLookModel.sample() 灌入。
## 空字典 = 未启用循环，theme()/palette_*() 回到离散三档（回归工具与静态档）。
## 非空时 theme(name) 的 name 参数被忽略 —— 循环中间态没有档名。
static var live_bundle: Dictionary = {}


static func theme(name: String) -> Dictionary:
	if not live_bundle.is_empty():
		return live_bundle
	return THEMES.get(name, THEMES["day"])


static func label(name: String) -> String:
	return str(theme(name).get("label", name))


## 生成 6 列（群系）× 3 行（暗/中/亮）的色板纹理。
static func palette_texture(name: String = DEFAULT_THEME) -> ImageTexture:
	var t: Dictionary = theme(name)
	var img: Image = Image.create(BIOMES.size(), 3, false, Image.FORMAT_RGBA8)
	var rows: Array = t["pal"]
	for b in range(BIOMES.size()):
		var triple: Array = rows[b]
		for r in range(3):
			var v = triple[r]
			var c: Color = v if v is Color else Color.html(str(v))
			# Image 的 y=0 在顶部，Godot 纹理 UV 的 v=0 也在顶部：
			# 直接写 y=r，shader 里 uv.y=(r+0.5)/3 就精确命中该行。
			img.set_pixel(b, r, Color(c.r, c.g, c.b, 1.0))
	# 采样端着色器统一声明 filter_nearest，这里不设置纹理过滤属性。
	return ImageTexture.create_from_image(img)


static func biome_id(name: String) -> float:
	var i: int = BIOMES.find(name)
	return float(maxi(i, 0))


static func palette_color(name: String, biome: int, row: int) -> Color:
	var t: Dictionary = theme(name)
	var rows: Array = t["pal"]
	var v = rows[biome][row]
	return v if v is Color else Color.html(str(v))
