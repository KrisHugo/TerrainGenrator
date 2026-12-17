shader_type spatial;
#include "res://shaders/toon_common.gdshaderinc"
render_mode cull_back, fog_disabled, depth_draw_opaque, ambient_light_disabled;

// 卡通地形（CPU 网格回退路径）。顶点色 rgb=群系色，a=群系 id；无需高度纹理。
uniform sampler2D palette_tex : filter_nearest, repeat_disable;
uniform vec3 sun_dir = vec3(-0.72, 0.45, -0.52);
uniform vec3 cam_pos = vec3(0.0);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 900.0;
uniform float fog_far = 900000.0;
uniform float sea_level = 0.0;
// 海岸带：海平面以上 beach_height 内铺沙滩色（沙=desert 三调色板）；见 toon_terrain.gdshader。
uniform float beach_height = 4.0;
uniform float beach_fade = 1.8;
// 顶点是 CPU 烘焙的最终世界高度（已乘 vex）；高度分层阈值按基础高度设计，
// 故需除以 vex 还原，与 GPU 顶点位移路径 h01 语义保持一致。
uniform float vex = 1.8;
uniform float facet_strength = 0.32;
uniform float jitter_strength = 0.075;
uniform float band_width = 0.02;
uniform float dither_amount = 0.004;
uniform float tint_strength = 0.42;
uniform float lod_fade = 1.0;
// P5 连片草皮：地表连续草纹（与 GPU 位移路径完全同源）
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
uniform float walk_cos = 0.643;

varying vec3 v_wpos;
varying vec3 v_wnormal;
varying vec3 v_col;
varying float v_biome;

vec3 palette_color(float biome, int row) {
	float b = clamp(floor(biome + 0.5), 0.0, 5.0);
	vec2 uv = vec2((b + 0.5) / 6.0, (float(row) + 0.5) / 3.0);
	return texture(palette_tex, uv).rgb;
}

void vertex() {
	v_wnormal = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	v_wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_col = COLOR.rgb;
	v_biome = COLOR.a;
}

void fragment() {
	// A1 去摩尔纹：不再用 dFdx/dFdy 的屏幕面法向——规则位移网格在透视下，
	// 跨三角面的屏幕导数会形成同心螺旋纹（夜色低对比下肉眼可见）。
	// 刻面色调改由【量化顶点法向】提供：顶点法向来自全局解析梯度、连续且跨环一致，
	// 量化成 6 档出低模色块观感，但没有屏幕空间的导数噪声。
	vec3 n = normalize(v_wnormal);
	vec3 sun = normalize(sun_dir);
	// 色阶 key：方位跟随真实光向（太阳/月亮），仰角固定在 ~20°（与 GPU 位移路径同式），
	// 避免正午/黄昏随仰角在三档色板间整片跳档；真实 sun 仍用于 S1 草影投影。
	vec2 skxz = sun.xz;
	float skl = length(skxz);
	skxz = skl > 1e-5 ? skxz / skl : vec2(-0.886, -0.464);
	vec3 key = normalize(vec3(skxz.x, 0.36, skxz.y));
	float ndl = clamp(dot(n, key) * 0.5 + 0.5, 0.0, 1.0);
	vec3 qn = normalize(floor(n * 6.0 + 0.5) / 6.0);
	float facet_ndl = clamp(dot(qn, key) * 0.5 + 0.5, 0.0, 1.0);
	// 连续低频斑驳（世界空间 95m 尺度），不再用屏幕 dither 或 floor(cell) 点描。
	// 全程连续 → 相机移动/LOD 切换都不会出现格子跳变或同心圆。
	float patch = toon_vnoise(v_wpos.xz / 95.0) * 2.0 - 1.0;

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
	// 海岸沙滩带（与 GPU 位移路径同式）：沙色三阶 + 滩线噪声 + 湿沙压暗。
	float sx = max(vex, 0.001);
	float ab0 = v_wpos.y - sea_level * sx;
	float beach_y = beach_height * sx;
	float bn = toon_vnoise(v_wpos.xz / 27.0 + vec2(1.7, 4.2));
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

	float h01 = clamp((v_wpos.y / max(vex, 0.001) - sea_level) / 1400.0, 0.0, 1.0);
	float hb = smoothstep(0.27, 0.34, h01) * 0.5 + smoothstep(0.61, 0.68, h01) * 0.5;
	col *= 0.92 + 0.11 * hb;
	float slope = 1.0 - abs(n.y);
	col = mix(col, palette_color(5.0, 1), smoothstep(0.38, 0.52, slope) * 0.55);

	// 世界空间低频色块：同一片草地 2~3 档绿，不沿气候等值线切成密集条纹。
	float tone = toon_vnoise(v_wpos.xz / 160.0 + vec2(3.7, -1.3));
	float tq = smoothstep(0.24, 0.36, tone) * 0.5 + smoothstep(0.60, 0.72, tone) * 0.5;
	float ratio = 0.93 + 0.11 * tq;
	float src_l = dot(v_col, vec3(0.3333));
	float pal_l = max(dot(mid, vec3(0.3333)), 0.02);
	ratio *= mix(1.0, clamp(src_l / pal_l, 0.85, 1.15), 0.20);
	float dist = distance(v_wpos, cam_pos);
	col *= mix(1.0, ratio, tint_strength * lod_fade);
	float face_fade = 1.0 - smoothstep(180.0, 1000.0, dist);
	col *= 1.0 + patch * jitter_strength * 2.0 * lod_fade * face_fade;

	// ---- S2 草地层（L0–L2 草叶脚下 + L3 100–300m 远景；300m+ 交回基础群系色 L4）----
	// 1) 草地层覆盖与草海 CoverageField 同源：260m/85m 覆盖场 × 坡度 × 海拔 × 海岸，
	//    不再用「群系==草原」硬阈值 —— 森林/其他群系里能长草叶的地方，地表也铺同色草层，
	//    草海在 L2→L3 交界处不会因下方突然换回深色群系色而露馅。
	float g_cov_big = toon_kvnoise(v_wpos.xz / 260.0, map_seed + 1201);
	float g_cov_mid = toon_kvnoise(v_wpos.xz / 85.0, map_seed + 1202);
	float g_cov_d = g_cov_big * 0.72 + g_cov_mid * 0.28;
	float g_cov_t = clamp((g_cov_d - cover_bias) / max(cover_width, 0.001), 0.0, 1.0);
	float g_cover = g_cov_t * g_cov_t * (3.0 - 2.0 * g_cov_t);
	float grass_mask = g_cover;
	float g_slope = 1.0 - smoothstep(0.14, 0.44, 1.0 - n.y);
	float g_ab = v_wpos.y - sea_level * sx;
	float g_high = 1.0 - smoothstep(760.0, 1180.0, g_ab);
	float g_shore = smoothstep(beach_y - 0.5 * sx, beach_y + beach_fade * sx, g_ab);
	float g_low = (0.72 + 0.28 * smoothstep(0.0, 60.0, g_ab)) * g_shore;
	float g_suit = g_cover * g_slope * g_high * g_low;
	float g_pres_suit = smoothstep(0.03, 0.50, g_suit);
	// 2) 草色底：与草海/稀疏草共用 toon_common.gdshaderinc 的 toon_grass_col，
	//    地表草层（L3）与草叶几何使用同一世界坐标色场，100m 过渡不再露馅。
	vec3 gcol = toon_grass_col(v_wpos.xz, grass_root_col, grass_tip_col, grass_dry_col,
			map_seed, time, wind_dir, toon_bayer4(FRAGCOORD.xy));
	// 3) 细碎草簇斑点已包含在 toon_grass_col 内。
	// 4) 混入地表：300m 内保留草地层，最后 45m 渐隐回基础群系色（L4）。
	float g_band = 1.0 - smoothstep(grass_ground_end - grass_ground_fade, grass_ground_end, dist);
	col = mix(col, gcol, clamp(g_pres_suit * grass_ground_strength * g_band, 0.0, 1.0));
	// 兼容调试视图 6/7 的变量名。
	vec3 carpet_col = gcol;
	float carpet_strength = grass_ground_strength;

	// ---- S1 风格化草影（零额外 pass）----
	// 1) 与 _grass_cover / CoverageField 同源的世界低频覆盖（260m + 85m），
	//    草海所在处地面才落影；再叠草群系 / 坡度 / 海拔门槛近似草密度。
	float sh_big = toon_kvnoise(v_wpos.xz / 260.0, map_seed + 1201);
	float sh_mid = toon_kvnoise(v_wpos.xz / 85.0, map_seed + 1202);
	float sh_d = sh_big * 0.72 + sh_mid * 0.28;
	float sh_t = clamp((sh_d - cover_bias) / max(cover_width, 0.001), 0.0, 1.0);
	float sh_cover = sh_t * sh_t * (3.0 - 2.0 * sh_t);
	float sh_slope = 1.0 - smoothstep(0.14, 0.44, 1.0 - n.y);
	float sh_ab = v_wpos.y - sea_level * sx;
	float sh_high = 1.0 - smoothstep(760.0, 1180.0, sh_ab);
	float sh_shore = smoothstep(beach_y - 0.5 * sx, beach_y + beach_fade * sx, sh_ab);
	float sh_low = (0.72 + 0.28 * smoothstep(0.0, 60.0, sh_ab)) * sh_shore;
	float sh_dens = sh_cover * sh_slope * sh_high * sh_low * 0.70;
	float sh_far = 1.0 - smoothstep(110.0, 240.0, dist);
	// S3 真实草簇阴影覆盖近景 15~100m；S1 风格化投影草影只在真实阴影范围之外接管
	// （sh_far_zone），二者不叠加；近景接触 AO 不经过 sh_far_zone，始终保留。
	float sh_gate = smoothstep(0.04, 0.34, sh_dens) * sh_far;
	float sh_far_zone = smoothstep(80.0, 150.0, dist);
	if (sh_gate > 0.001) {
		// 2) 地面草影：沿太阳投影偏移采样草簇（草高 × 1/tan 高度角），带阵风轻摆；
		//    地面点 p + 太阳方向×影长 正是投下这影子的草的位置。
		vec2 sh_sh = sun.xz;
		sh_sh = dot(sh_sh, sh_sh) > 1e-6 ? normalize(sh_sh) : vec2(0.7, 0.7);
		float sh_len = grass_shadow_proj * clamp(1.0 / max(sun.y, 0.22), 0.8, 3.6);
		float sh_wind = sin(time * 1.15 + dot(v_wpos.xz, wind_dir) * 0.07);
		vec2 sh_p = v_wpos.xz + sh_sh * sh_len + wind_dir * (sh_wind * 0.42);
		// 草簇尺度（~1.2m / ~0.4m）：细碎成簇的斑点影，而不是大片阴云。
		float sh_c1 = toon_vnoise(sh_p * 0.83 + vec2(2.3, 5.1));
		float sh_c2 = toon_vnoise(sh_p * 2.35 + vec2(7.7, 1.9));
		float sh_field = sh_c1 * 0.66 + sh_c2 * 0.34;
		// 两阶色块 + 屏幕空间抖边（与草海/雾的量化风格一致）；草越密影越满。
		float sh_dn = clamp(sh_dens * 1.35, 0.0, 1.0);
		float sh_q1 = 0.56 + 0.13 * (1.0 - sh_dn);
		float sh_q2 = sh_q1 + 0.15;
		float sh_jit = (toon_bayer4(FRAGCOORD.xy) - 0.5) * 0.09;
		float sh_s1 = smoothstep(sh_q1 - 0.045 + sh_jit, sh_q1 + 0.045 + sh_jit, sh_field);
		float sh_s2 = smoothstep(sh_q2 - 0.045 + sh_jit, sh_q2 + 0.045 + sh_jit, sh_field);
		float sh_k = (0.60 * sh_s1 + 0.40 * sh_s2) * sh_gate * sh_far_zone;
		if (sh_k > 0.002) {
			// 暗部以冷暗为主、少量混入调色板 shadow 色（保色相，不发紫）。
			vec3 sh_col = palette_color(biome, 0);
			vec3 sh_tint = mix(col * 0.64, sh_col * 0.50, 0.24);
			col = mix(col, sh_tint, clamp(sh_k * grass_shadow_strength, 0.0, 1.0));
		}
		// 3) 近景接触阴影：草根周围地面按密度压暗一圈（细碎根影），让草「扎」在地上。
		float sh_near = 1.0 - smoothstep(8.0, 26.0, dist);
		if (sh_near > 0.001) {
			float sh_root = smoothstep(0.38, 0.62, toon_vnoise(v_wpos.xz * 1.55 + vec2(3.1, 8.7)));
			float sh_contact = sh_near * smoothstep(0.04, 0.34, sh_dens) * (0.35 + 0.65 * sh_root);
			col = mix(col, col * vec3(0.70, 0.77, 0.72),
					clamp(sh_contact * grass_shadow_contact, 0.0, 1.0));
		}
	}


	float gnoise = toon_vnoise(v_wpos.xz / 32.0 + vec2(11.0, 7.0));
	float glint = smoothstep(0.84, 0.92, ndl) * smoothstep(0.62, 0.74, gnoise);
	col += vec3(0.14, 0.12, 0.08) * glint * lod_fade;

	// S3 真方向光阴影：阴影 map 命中处的暗部配色。
	// 与 S1 地面草影同一套「冷暗 + 一点调色板 shadow 色」配方，二者色调一致。
	vec3 cast_tint = mix(col * 0.64, palette_color(biome, 0) * 0.50, 0.24);
	vec3 col_cast = mix(col, cast_tint, clamp(cast_shadow_strength, 0.0, 1.0));

	// 统一雾链路：所有受光材质同一 fog_near/fog_far、同一 sRGB→线性打包路径。
	float f = smoothstep(fog_near, fog_far, dist);
	vec3 packed_albedo;
	vec3 packed_emission;
	toon_pack_colors(col, col_cast, fog_color, f, packed_albedo, packed_emission);
	ALBEDO = packed_albedo;
	EMISSION = packed_emission;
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
		else if (debug_view == 8) {
			bool ok = n.y >= walk_cos;
			float steep = clamp((walk_cos - n.y) / max(walk_cos, 0.001), 0.0, 1.0);
			dcol = ok ? vec3(0.18, 0.78, 0.30) : mix(vec3(0.90, 0.80, 0.20), vec3(0.88, 0.16, 0.12), steep);
		}
		ALBEDO = vec3(0.0);
		EMISSION = dcol;
	}
}

// S3 真方向光：shadow map 可见度 + 太阳色/能量。片元已按 sun_dir 完成三阶色板选色，
// 这里只把「亮部增量」按真实光照与阴影可见度混合：地面随昼夜/光向变化，影内仍是色板暗部。
void light() {
	// 真方向光阴影 × 体积云影：全部受光材质共用同一条可见度公式。
	float vis = clamp(ATTENUATION, 0.0, 1.0)
			* toon_cloud_shadow(v_wpos, sun_dir, time);
	DIFFUSE_LIGHT += LIGHT_COLOR * vis * TOON_LIGHT_GAIN;
}
