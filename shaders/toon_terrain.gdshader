shader_type spatial;
render_mode cull_back, fog_disabled, depth_draw_opaque, ambient_light_disabled;

// 卡通地形（GPU 位移路径）。写实 PBR/GGX/高精度阴影全部不参与：
// 亮部/暗部各查一张色板，wrap 光照只用来选择色阶，不用来做连续明暗。
// data_tex = (基础高度, ocean, gx, gz)；color_tex.rgb = 原始群系色，a = 群系 id。
uniform sampler2D data_tex : filter_nearest, repeat_disable;
uniform sampler2D color_tex : filter_nearest, repeat_disable;
uniform sampler2D palette_tex : filter_nearest, repeat_disable;
uniform float vex = 1.0;
uniform float gap_near = 2.4;
uniform float gap_far = 40.0;
uniform float gap_r0 = 1440.0;
uniform float gap_r1 = 5760.0;
uniform vec3 sun_dir = vec3(-0.72, 0.45, -0.52);
uniform vec3 cam_pos = vec3(0.0);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91); // sRGB 编码：混雾后末尾统一 pow(2.2)
uniform float fog_near = 120.0;  // P0-1：默认值兜底，运行时由 ToonStyle.apply_params 注入
uniform float fog_far = 880.0;
uniform float sea_level = 0.0;
// 海岸带：海平面以上 beach_height 内铺沙滩色（沙=desert 三调色板，昼夜跟随主题），
// 这段高度不长草、不落 S1 地面草影（与 CoverageField / 草海同一组 ToonStyle 参数）。
uniform float beach_height = 4.0;
uniform float beach_fade = 1.8;
uniform float facet_strength = 0.32;
uniform float jitter_strength = 0.075;
uniform float band_width = 0.02;
uniform float dither_amount = 0.004;
uniform float tint_strength = 0.42;
uniform float lod_fade = 1.0;
// P5 连片草皮：地表连续草纹（世界空间确定性，沿风向缓慢漂移）
uniform float time = 0.0;
uniform vec2 wind_dir = vec2(0.82, 0.57);
// S2 草地层（L0–L2 草叶脚下 + L3 100–300m 远景；300m+ 交回基础群系色）：
// 颜色与草海同源（ToonStyle 色板：grass_root/tip/dry，与 GrassScatter.apply_theme 一致）。
uniform vec3 grass_root_col = vec3(0.20, 0.34, 0.13);
uniform vec3 grass_tip_col = vec3(0.62, 0.74, 0.32);
uniform vec3 grass_dry_col = vec3(0.72, 0.63, 0.30);
uniform float grass_ground_strength = 0.92;
uniform float grass_ground_end = 300.0;
uniform float grass_ground_fade = 110.0;
// S1 风格化草影（零额外 pass）：覆盖场复刻 + 太阳投影两阶草影 + 近景接触阴影。
uniform int map_seed = 1;
uniform float cover_bias = 0.28;
uniform float cover_width = 0.16;
uniform float grass_shadow_strength = 0.78;
uniform float grass_shadow_contact = 0.20;
uniform float grass_shadow_proj = 1.5;
// S3 真方向光阴影：shadow map 命中处落到与 S1 地面草影同一套冷暗配方。
uniform float cast_shadow_strength = 0.78;
// 调试可视化：0=正常 1=LOD环着色 2=法向 3=色板索引 4=斑驳密度 6=草地覆盖
uniform int debug_view = 0;
uniform vec3 debug_tint = vec3(1.0, 0.0, 0.0);
uniform float cell_size = 22.5;
// F2 调试视图 8：坡度可走性。walk_cos = cos(角色可走最大角)。
uniform float walk_cos = 0.643;

varying vec3 v_wpos;
varying vec3 v_wnormal;
varying vec3 v_col;
varying float v_biome;

// 整数位运算哈希：世界坐标达 1e4~1e5 量级时 sin(dot(p,·)) 精度丢失出同心圆纹。
// 全程整数运算、确定性、不受坐标量级影响，与 CPU 回退路径 hash21 完全一致。
float hash21(vec2 p) {
	uvec2 q = uvec2(ivec2(p)) * uvec2(374761393u, 668265263u);
	uint h = q.x ^ q.y;
	h = (h ^ (h >> 13u)) * 1274126177u;
	h ^= h >> 16u;
	return float(h & 0x00FFFFFFu) / 16777216.0;
}
// 连续值噪声：整数格点哈希 + smoothstep 插值。
// 保留整数哈希的精确性（不受 1e5 世界坐标影响），但没有 floor 格子硬边，
// 用它替换屏幕 dither 与 floor(cell) 点描——后者在夜色低对比下放大成同心圆纹。
float vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	float a = hash21(i);
	float b = hash21(i + vec2(1.0, 0.0));
	float c = hash21(i + vec2(0.0, 1.0));
	float d = hash21(i + vec2(1.0, 1.0));
	return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}



// ---- S1 草影：与 TerrainKernel.value_noise 逐位一致的哈希/值噪声 ----
float k_hash2(int ix, int iz, int sd) {
	uint h = uint(ix) * 374761393u + uint(iz) * 668265263u + uint(sd) * 1442695041u;
	h = (h ^ (h >> 13u)) * 1274126177u;
	return float(h ^ (h >> 16u)) / 4294967295.0;
}
float k_vnoise(vec2 p, int sd) {
	vec2 fl = floor(p);
	ivec2 i = ivec2(fl);
	vec2 f = p - fl;
	float u = f.x * f.x * f.x * (f.x * (f.x * 6.0 - 15.0) + 10.0);
	float v = f.y * f.y * f.y * (f.y * (f.y * 6.0 - 15.0) + 10.0);
	float a = k_hash2(i.x, i.y, sd);
	float b = k_hash2(i.x + 1, i.y, sd);
	float c = k_hash2(i.x, i.y + 1, sd);
	float d = k_hash2(i.x + 1, i.y + 1, sd);
	return (a + (b - a) * u) * (1.0 - v) + (c + (d - c) * u) * v;
}
// 4x4 有序抖动（与草海一致的屏幕空间固定路径，不随相机闪烁）。
float bayer4(vec2 c) {
	const float m[16] = float[16](
		 0.0,  8.0,  2.0, 10.0,
		12.0,  4.0, 14.0,  6.0,
		 3.0, 11.0,  1.0,  9.0,
		15.0,  7.0, 13.0,  5.0);
	ivec2 p = ivec2(mod(floor(c), 4.0));
	return m[p.y * 4 + p.x] / 16.0;
}

vec3 palette_color(float biome, int row) {
	float b = clamp(floor(biome + 0.5), 0.0, 5.0);
	vec2 uv = vec2((b + 0.5) / 6.0, (float(row) + 0.5) / 3.0);
	return texture(palette_tex, uv).rgb;
}

void vertex() {
	vec4 d = texture(data_tex, UV);
	float h = d.r;
	float ocean = d.g;
	vec2 grad = d.ba;
	float r = max(abs(VERTEX.x), abs(VERTEX.z));
	float t = clamp((r - gap_r0) / (gap_r1 - gap_r0), 0.0, 1.0);
	t = t * t * (3.0 - 2.0 * t);
	float gap = mix(gap_near, gap_far, t);
	float hy = h * vex;
	if (ocean > 0.5) {
		// 水陆以海平面封顶再下沉：kernel ocean(c<0) 与高度不同步，近岸有
		// ocean=1 但 h>0 的格；只减 gap 仍会高出海面（视觉"凸起"）。
		hy = min(hy, sea_level) - gap;
	}
	VERTEX.y = hy;
	vec3 wn = normalize(vec3(-grad.x, 1.0, -grad.y));
	NORMAL = wn;
	v_wnormal = normalize((MODEL_MATRIX * vec4(wn, 0.0)).xyz);
	v_wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	vec4 c = texture(color_tex, UV);
	v_col = c.rgb;
	v_biome = c.a;
}

void fragment() {
	// A1 去摩尔纹：不再用 dFdx/dFdy 的屏幕面法向——规则位移网格在透视下，
	// 跨三角面的屏幕导数会形成同心螺旋纹（夜色低对比下肉眼可见）。
	// 刻面色调改由【量化顶点法向】提供：顶点法向来自全局解析梯度、连续且跨环一致，
	// 量化成 6 档出低模色块观感，但没有屏幕空间的导数噪声。
	vec3 n = normalize(v_wnormal);
	vec3 sun = normalize(sun_dir);
	// 色阶 key：方位跟随真实光向（太阳/月亮），仰角固定在 ~20°。直接用真实仰角会让
	// 平地 ndl 正午飙到 0.92（跳亮部色）、黄昏掉到 0.57（整片跳暗部紫），三档色阶随昼夜乱跳；
	// 真实光向仍用于 S1 地面草影投影（与 S3 真阴影同向）。
	vec2 skxz = sun.xz;
	float skl = length(skxz);
	skxz = skl > 1e-5 ? skxz / skl : vec2(-0.886, -0.464);
	vec3 key = normalize(vec3(skxz.x, 0.36, skxz.y));
	float ndl = clamp(dot(n, key) * 0.5 + 0.5, 0.0, 1.0);
	vec3 qn = normalize(floor(n * 6.0 + 0.5) / 6.0);
	float facet_ndl = clamp(dot(qn, key) * 0.5 + 0.5, 0.0, 1.0);
	// 世界空间确定性面片抖动：切换 LOD / 换中心时同一块地仍取同一值。
	// 连续低频斑驳（世界空间 95m 尺度），不再用屏幕 dither 或 floor(cell) 点描。
	// 全程连续 → 相机移动/LOD 切换都不会出现格子跳变或同心圆。
	float patch = vnoise(v_wpos.xz / 95.0) * 2.0 - 1.0;

	// 只有两道极窄过渡带：2~3 阶，像手绘分层而不是连续渐变。
	float b1 = smoothstep(0.60 - band_width, 0.60 + band_width, ndl);
	float b2 = smoothstep(0.80 - band_width, 0.80 + band_width, ndl);
	// 群系索引从插值后的原始群系色就近分类得到，而不是插值每个顶点的整数 id：
	// 后者会在相邻三角形之间高频翻转，在坡面上织出密集的"等高线"噪声。
	float biome = 1.0;
	float best_d = 1e9;
	for (int i = 0; i < 6; i++) {
		vec3 pc = palette_color(float(i), 1);
		vec3 diff = v_col - pc;
		float d = dot(diff, diff);
		if (d < best_d) { best_d = d; biome = float(i); }
	}
	vec3 shadow = palette_color(biome, 0);
	vec3 mid = palette_color(biome, 1);
	vec3 bright = palette_color(biome, 2);
	vec3 col = mix(mix(shadow, mid, b1), bright, b2);
	// 海岸沙滩带：海面以上 beach_height 内铺沙色（色板 desert 三阶，随昼夜同步）；
	// 世界噪声让滩线自然弯曲，靠水线一圈是压暗偏冷的湿沙；坡陡处后面 rock_mix 盖回岩色。
	float sx = max(vex, 0.001);
	float ab0 = v_wpos.y - sea_level * sx;
	float beach_y = beach_height * sx;
	float bn = vnoise(v_wpos.xz / 27.0 + vec2(1.7, 4.2));
	float beach_top = beach_y + (bn - 0.5) * 1.3 * sx;
	float sand_k = smoothstep(-2.0 * sx, -0.3 * sx, ab0)
			* (1.0 - smoothstep(beach_top - 1.1 * sx, beach_top, ab0));
	if (sand_k > 0.001) {
		vec3 sand = mix(mix(palette_color(3.0, 0), palette_color(3.0, 1), b1),
				palette_color(3.0, 2), b2);
		float wet_k = 1.0 - smoothstep(-0.4 * sx, 1.0 * sx, ab0);
		sand = mix(sand, sand * vec3(0.80, 0.78, 0.76), wet_k * 0.60);
		col = mix(col, sand, sand_k);
	}
	col *= 1.0 + (facet_ndl - ndl) * facet_strength * lod_fade;

	// 高度/坡度分层：同一群系内部再切 2~3 档色阶（草绿→黄绿→赭石）。
	float h01 = clamp((v_wpos.y / max(vex, 0.001) - sea_level) / 1400.0, 0.0, 1.0);
	float hb = smoothstep(0.27, 0.34, h01) * 0.5 + smoothstep(0.61, 0.68, h01) * 0.5;
	col *= 0.92 + 0.11 * hb;
	float slope = 1.0 - abs(n.y);
	float rock_mix = smoothstep(0.38, 0.52, slope);
	col = mix(col, palette_color(5.0, 1), rock_mix * 0.55);

	// 低频色调偏移：按世界空间 160m 格取确定性档位，同一片草地 2~3 档绿。
	// 不用原始混合色的连续比值做量化——那会沿气候等值线切出密集等高线纹。
	float tone = vnoise(v_wpos.xz / 160.0 + vec2(3.7, -1.3));
	float tq = smoothstep(0.24, 0.36, tone) * 0.5 + smoothstep(0.60, 0.72, tone) * 0.5;
	float ratio = 0.93 + 0.11 * tq;
	float src_l = dot(v_col, vec3(0.3333));
	float pal_l = max(dot(mid, vec3(0.3333)), 0.02);
	ratio *= mix(1.0, clamp(src_l / pal_l, 0.85, 1.15), 0.20);
	col *= mix(1.0, ratio, tint_strength * lod_fade);

	// 手绘拼色：面片级 0.95~1.05 确定性乘色，远处衰减防止噪点闪烁。
	float dist = distance(v_wpos, cam_pos);
	float face_fade = 1.0 - smoothstep(180.0, 1000.0, dist);
	col *= 1.0 + patch * jitter_strength * 2.0 * lod_fade * face_fade;

	// ---- S2 草地层（L0–L2 草叶脚下 + L3 100–300m 远景；300m+ 交回基础群系色 L4）----
	// 1) S3：草色地表层由「适生条件」（群系/坡度/海拔）决定，不再被 85m 疏密覆盖阈值切硬边。
	float grass_mask = 1.0 - smoothstep(0.25, 0.75, abs(biome - 1.0));
	float g_slope = 1.0 - smoothstep(0.14, 0.44, 1.0 - n.y);
	float g_ab = v_wpos.y - sea_level * sx;
	float g_high = 1.0 - smoothstep(760.0, 1180.0, g_ab);
	// 海岸排除：沙滩带及以上才长草（海滩/水下无草色地表层）
	float g_shore = smoothstep(beach_y - 0.5 * sx, beach_y + beach_fade * sx, g_ab);
	float g_low = (0.72 + 0.28 * smoothstep(0.0, 60.0, g_ab)) * g_shore;
	float g_suit = grass_mask * g_slope * g_high * g_low;
	float g_pres_suit = smoothstep(0.02, 0.42, g_suit);
	// 2) 草色底：以草叶平均色为基准，叠连续低频色差 + 顺风风浪带（幅度小，不做大片硬分色）。
	vec3 g_base = mix(mix(grass_root_col, grass_tip_col, 0.60), grass_dry_col, 0.07) * 0.94;
	float gt1 = k_vnoise(v_wpos.xz / 48.0 + vec2(2.1, 7.3), map_seed + 1401);
	float gt2 = k_vnoise(v_wpos.xz / 15.0 + vec2(8.7, 1.9), map_seed + 1403);
	float gtone = mix(0.94, 1.12, clamp(gt1 * 0.6 + gt2 * 0.4, 0.0, 1.0));
	vec2 gwd = normalize(wind_dir + vec2(1e-4, 0.0));
	float gw = k_vnoise(v_wpos.xz * 0.028 - gwd * (time * 0.038), map_seed + 1402);
	gtone *= 0.95 + 0.10 * gw;
	vec3 gcol = g_base * gtone;
	// 3) 细碎草簇斑点（约 2.6m / 1.1m 两级，阈值切碎，屏幕 bayer 抖边）：
	//    亮尖（受光梢部）与暗坑（根/叶隙）都是零散小点，不连成大片迷彩色块。
	float gs1 = vnoise(v_wpos.xz * 0.40 + vec2(5.3, 2.1));
	float gs2 = vnoise(v_wpos.xz * 0.92 + vec2(1.7, 9.4));
	float gsp = gs1 * 0.56 + gs2 * 0.44 + (bayer4(FRAGCOORD.xy) - 0.5) * 0.07;
	float g_dark_sp = 1.0 - smoothstep(0.26, 0.36, gsp);
	float g_lit_sp = smoothstep(0.63, 0.73, gsp);
	gcol = mix(gcol, grass_root_col * 0.72, g_dark_sp * 0.36);
	gcol = mix(gcol, mix(grass_tip_col, grass_dry_col, 0.18) * 1.00, g_lit_sp * 0.36);
	// 枯黄斑：少量低频黄斑，与草叶 dry_color 同色。
	float gdry = smoothstep(0.62, 0.76, vnoise(v_wpos.xz * 0.048 + vec2(4.1, 8.3))) * 0.22;
	gcol = mix(gcol, grass_dry_col, gdry * 0.50);
	// 4) 混入地表：300m 内保留草地层，最后 45m 渐隐回基础群系色（L4）。
	float g_band = 1.0 - smoothstep(grass_ground_end - grass_ground_fade, grass_ground_end, dist);
	col = mix(col, gcol, clamp(g_pres_suit * grass_ground_strength * g_band, 0.0, 1.0));
	// 兼容调试视图 6/7 的变量名。
	vec3 carpet_col = gcol;
	float carpet_strength = grass_ground_strength;

	// ---- S1 风格化草影（零额外 pass）----
	// 1) 与 _grass_cover / CoverageField 同源的世界低频覆盖（260m + 85m），
	//    草海所在处地面才落影；再叠草群系 / 坡度 / 海拔门槛近似草密度。
	float sh_big = k_vnoise(v_wpos.xz / 260.0, map_seed + 1201);
	float sh_mid = k_vnoise(v_wpos.xz / 85.0, map_seed + 1202);
	float sh_d = sh_big * 0.72 + sh_mid * 0.28;
	float sh_t = clamp((sh_d - cover_bias) / max(cover_width, 0.001), 0.0, 1.0);
	float sh_cover = sh_t * sh_t * (3.0 - 2.0 * sh_t);
	float sh_slope = 1.0 - smoothstep(0.14, 0.44, 1.0 - n.y);
	float sh_ab = v_wpos.y - sea_level * sx;
	float sh_high = 1.0 - smoothstep(760.0, 1180.0, sh_ab);
	float sh_shore = smoothstep(beach_y - 0.5 * sx, beach_y + beach_fade * sx, sh_ab);
	float sh_low = (0.72 + 0.28 * smoothstep(0.0, 60.0, sh_ab)) * sh_shore;
	float sh_dens = sh_cover * grass_mask * sh_slope * sh_high * sh_low * 0.70;
	float sh_far = 1.0 - smoothstep(110.0, 240.0, dist);
	float sh_gate = smoothstep(0.04, 0.34, sh_dens) * sh_far;
	if (sh_gate > 0.001) {
		// 2) 地面草影：沿太阳投影偏移采样草簇（草高 × 1/tan 高度角），带阵风轻摆；
		//    地面点 p + 太阳方向×影长 正是投下这影子的草的位置。
		vec2 sh_sh = sun.xz;
		sh_sh = dot(sh_sh, sh_sh) > 1e-6 ? normalize(sh_sh) : vec2(0.7, 0.7);
		float sh_len = grass_shadow_proj * clamp(1.0 / max(sun.y, 0.22), 0.8, 3.6);
		float sh_wind = sin(time * 1.15 + dot(v_wpos.xz, wind_dir) * 0.07);
		vec2 sh_p = v_wpos.xz + sh_sh * sh_len + wind_dir * (sh_wind * 0.42);
		// 草簇尺度（~1.2m / ~0.4m）：细碎成簇的斑点影，而不是大片阴云。
		float sh_c1 = vnoise(sh_p * 0.83 + vec2(2.3, 5.1));
		float sh_c2 = vnoise(sh_p * 2.35 + vec2(7.7, 1.9));
		float sh_field = sh_c1 * 0.66 + sh_c2 * 0.34;
		// 两阶色块 + 屏幕空间抖边（与草海/雾的量化风格一致）；草越密影越满。
		// 斑驳收敛：阈值略抬（影块更疏）+ 抖边带宽，避免整片草地变成黑白碎斑。
		float sh_dn = clamp(sh_dens * 1.35, 0.0, 1.0);
		float sh_q1 = 0.56 + 0.13 * (1.0 - sh_dn);
		float sh_q2 = sh_q1 + 0.15;
		float sh_jit = (bayer4(FRAGCOORD.xy) - 0.5) * 0.09;
		float sh_s1 = smoothstep(sh_q1 - 0.045 + sh_jit, sh_q1 + 0.045 + sh_jit, sh_field);
		float sh_s2 = smoothstep(sh_q2 - 0.045 + sh_jit, sh_q2 + 0.045 + sh_jit, sh_field);
		float sh_k = (0.60 * sh_s1 + 0.40 * sh_s2) * sh_gate;
		if (sh_k > 0.002) {
			// 暗部以冷暗为主、少量混入调色板 shadow 色（保色相，不发紫）。
			vec3 sh_col = palette_color(biome, 0);
			vec3 sh_tint = mix(col * 0.64, sh_col * 0.50, 0.24);
			col = mix(col, sh_tint, clamp(sh_k * grass_shadow_strength, 0.0, 1.0));
		}
		// 3) 近景接触阴影：草根周围地面按密度压暗一圈（细碎根影），让草「扎」在地上。
		float sh_near = 1.0 - smoothstep(8.0, 26.0, dist);
		if (sh_near > 0.001) {
			float sh_root = smoothstep(0.38, 0.62, vnoise(v_wpos.xz * 1.55 + vec2(3.1, 8.7)));
			float sh_contact = sh_near * smoothstep(0.04, 0.34, sh_dens) * (0.35 + 0.65 * sh_root);
			col = mix(col, col * vec3(0.70, 0.77, 0.72),
					clamp(sh_contact * grass_shadow_contact, 0.0, 1.0));
		}
	}


	// 形状化高光：阈值化成块状亮斑，不做 GGX 连续衰减。
	float gnoise = vnoise(v_wpos.xz / 32.0 + vec2(11.0, 7.0));
	float glint = smoothstep(0.84, 0.92, ndl) * smoothstep(0.62, 0.74, gnoise);
	col += vec3(0.14, 0.12, 0.08) * glint * lod_fade;

	// S3 真方向光阴影：阴影 map 命中处的暗部配色。
	// 与 S1 地面草影同一套「冷暗 + 一点调色板 shadow 色」配方，二者色调一致。
	vec3 cast_tint = mix(col * 0.64, palette_color(biome, 0) * 0.50, 0.24);
	vec3 col_cast = mix(col, cast_tint, clamp(cast_shadow_strength, 0.0, 1.0));

	// 高度 + 距离的色带雾：远景直接融进天空色，顺带藏掉 LOD 环边界。
	float f = smoothstep(fog_near, fog_far, dist);
	float lowland = 1.0 - smoothstep(sea_level + 60.0, sea_level + 1100.0, v_wpos.y);
	f = clamp(f * (1.0 + 0.5 * lowland), 0.0, 1.0);
	// S2：取消 6 档雾量化 —— 高空俯视时量化会在 100~300m 切出一圈圈同心色弧。
	vec3 col_lit_s = mix(col, fog_color, f);
	vec3 col_sh_s = mix(col_cast, fog_color, f);

	// P8：色板 LUT 与 fog_color 都是 sRGB 编码值（Color.html / 手填 Color），
	// 而 ALBEDO 要的是线性值。缺这一步会让 Godot 输出阶段再做一次 linear→sRGB，
	// 于是夜色本应很暗的 #3C5C63 被二次提亮成灰白（实测 texel .235→显示 .52）。
	vec3 lin_lit = pow(max(col_lit_s, vec3(0.0)), vec3(2.2));
	vec3 lin_sh = pow(max(col_sh_s, vec3(0.0)), vec3(2.2));
	// S3 两色打包：ALBEDO 承载「亮部增量」、EMISSION 承载「暗部底色」；
	// 自定义 light() 输出 LIGHT_COLOR×阴影可见度 → 最终 = mix(暗部, 亮部, 可见度)。
	// 阴影 map 命中时精确落到色板暗部配色，而不是简单乘黑。
	lin_sh = min(lin_sh, lin_lit);
	ALBEDO = max(lin_lit - lin_sh, vec3(0.0));
	EMISSION = lin_sh;
	SPECULAR = 0.0;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;

	// 调试可视化（正常渲染时 debug_view=0，零开销分支）
	if (debug_view != 0) {
		vec3 dcol = vec3(0.0);
		if (debug_view == 1) dcol = debug_tint;                       // LOD 环着色
		else if (debug_view == 2) dcol = n * 0.5 + 0.5;               // 顶点法向
		else if (debug_view == 3) dcol = vec3(biome / 5.0);            // 色板索引灰度
		else if (debug_view == 4) dcol = vec3(patch * 0.5 + 0.5);     // 面片拼色/overdraw 密度
		else if (debug_view == 6) dcol = vec3(grass_mask);              // P5 草地覆盖
		else if (debug_view == 7) dcol = carpet_col;                    // P5 草皮底色调试
		else if (debug_view == 8) {                                    // 坡度可走性：绿=可走 红=过陡
			bool ok = n.y >= walk_cos;
			float steep = clamp((walk_cos - n.y) / max(walk_cos, 0.001), 0.0, 1.0);
			dcol = ok ? vec3(0.18, 0.78, 0.30) : mix(vec3(0.90, 0.80, 0.20), vec3(0.88, 0.16, 0.12), steep);
		}
		else if (debug_view == 9) dcol = vec3(g_pres_suit);             // S3 草地层适生权重
		ALBEDO = vec3(0.0);
		EMISSION = dcol;
	}
}

// S3 真方向光：shadow map 可见度 + 太阳色/能量。片元已按 sun_dir 完成三阶色板选色，
// 这里只把「亮部增量」按真实光照与阴影可见度混合：地面随昼夜/光向变化，影内仍是色板暗部。
void light() {
	float vis = clamp(ATTENUATION, 0.0, 1.0);
	DIFFUSE_LIGHT += LIGHT_COLOR * vis / PI;
}
