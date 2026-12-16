shader_type spatial;
render_mode unshaded, cull_back, fog_disabled, depth_draw_opaque;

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
uniform float facet_strength = 0.32;
uniform float jitter_strength = 0.075;
uniform float band_width = 0.02;
uniform float dither_amount = 0.004;
uniform float tint_strength = 0.42;
uniform float lod_fade = 1.0;
// P5 连片草皮：地表连续草纹（世界空间确定性，沿风向缓慢漂移）
uniform float time = 0.0;
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform float carpet_strength = 0.42;
uniform float carpet_scale = 1.9;
uniform float carpet_fade = 520.0;
// S1 风格化草影（零额外 pass）：覆盖场复刻 + 太阳投影两阶草影 + 近景接触阴影。
uniform int map_seed = 1;
uniform float cover_bias = 0.28;
uniform float cover_width = 0.16;
uniform float grass_shadow_strength = 0.48;
uniform float grass_shadow_contact = 0.20;
uniform float grass_shadow_proj = 1.5;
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
	VERTEX.y = h * vex - ocean * gap;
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
	float ndl = clamp(dot(n, sun) * 0.5 + 0.5, 0.0, 1.0);
	vec3 qn = normalize(floor(n * 6.0 + 0.5) / 6.0);
	float facet_ndl = clamp(dot(qn, sun) * 0.5 + 0.5, 0.0, 1.0);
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

	// P5 连片草皮：仅作用于草地群系。把世界坐标投到风向/横风轴，
	// 横风细条纹 + 沿风低频浪形成"一整片草皮在走"的观感；不做逐叶几何。
	// 条纹随距离淡出，极远环只保留原有群系色块，避免高频别名。
	float grass_mask = 1.0 - smoothstep(0.25, 0.75, abs(biome - 1.0));
	float carpet_near = 1.0 - smoothstep(carpet_fade * 0.35, carpet_fade, dist);
	// 地面是静态背景色，绝不能随 time 滚动：滚动的细纹会被误读成"整片地面在移动"。
	// 低频世界空间色块（周期 ~12m）只负责草海间隙的深浅变化；真正的随风起伏交给草叶几何。
	vec2 cuv = v_wpos.xz * carpet_scale;
	float strands = vnoise(cuv + vec2(3.7, -1.3));
	float band_c = smoothstep(0.42, 0.58, strands);
	// 只用草地群系自己的三阶色板，不混森林/岩石色 —— 否则出现灰黑交错糊块。
	vec3 carpet_dark = palette_color(1.0, 0);
	vec3 carpet_mid = palette_color(1.0, 1);
	vec3 carpet_bright = palette_color(1.0, 2);
	vec3 carpet_col = mix(carpet_dark, carpet_mid, smoothstep(0.20, 0.52, strands));
	carpet_col = mix(carpet_col, carpet_bright, smoothstep(0.58, 0.82, strands));
	// P8：原来的 pow(1.55) 反 gamma hack 已移除——色板统一在片元末尾转线性，
	// 这里保留的是 sRGB 色板原值，再压暗会与末尾的 pow(2.2) 双重压暗。
	col = mix(col, carpet_col, grass_mask * min(carpet_strength, 0.6) * carpet_near);
	col += vec3(0.02, 0.03, 0.01) * band_c * grass_mask * carpet_strength * carpet_near;

	// ---- S1 风格化草影（零额外 pass）----
	// 1) 与 _grass_cover / CoverageField 同源的世界低频覆盖（260m + 85m），
	//    草海所在处地面才落影；再叠草群系 / 坡度 / 海拔门槛近似草密度。
	float sh_big = k_vnoise(v_wpos.xz / 260.0, map_seed + 1201);
	float sh_mid = k_vnoise(v_wpos.xz / 85.0, map_seed + 1202);
	float sh_d = sh_big * 0.72 + sh_mid * 0.28;
	float sh_t = clamp((sh_d - cover_bias) / max(cover_width, 0.001), 0.0, 1.0);
	float sh_cover = sh_t * sh_t * (3.0 - 2.0 * sh_t);
	float sh_slope = 1.0 - smoothstep(0.14, 0.44, 1.0 - n.y);
	float sh_ab = v_wpos.y - sea_level * max(vex, 0.001);
	float sh_high = 1.0 - smoothstep(760.0, 1180.0, sh_ab);
	float sh_low = 0.72 + 0.28 * smoothstep(0.0, 60.0, sh_ab);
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
		float sh_dn = clamp(sh_dens * 1.6, 0.0, 1.0);
		float sh_q1 = 0.53 + 0.15 * (1.0 - sh_dn);
		float sh_q2 = sh_q1 + 0.14;
		float sh_jit = (bayer4(FRAGCOORD.xy) - 0.5) * 0.06;
		float sh_s1 = smoothstep(sh_q1 - 0.030 + sh_jit, sh_q1 + 0.030 + sh_jit, sh_field);
		float sh_s2 = smoothstep(sh_q2 - 0.030 + sh_jit, sh_q2 + 0.030 + sh_jit, sh_field);
		float sh_k = (0.60 * sh_s1 + 0.40 * sh_s2) * sh_gate;
		if (sh_k > 0.002) {
			// 暗部以冷暗为主、少量混入调色板 shadow 色（保色相，不发紫）。
			vec3 sh_col = palette_color(biome, 0);
			vec3 sh_tint = mix(col * 0.64, sh_col, 0.24);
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

	// 高度 + 距离的色带雾：远景直接融进天空色，顺带藏掉 LOD 环边界。
	float f = smoothstep(fog_near, fog_far, dist);
	float lowland = 1.0 - smoothstep(sea_level + 60.0, sea_level + 1100.0, v_wpos.y);
	f = clamp(f * (1.0 + 0.5 * lowland), 0.0, 1.0);
	f = floor(f * 6.0 + 0.5) / 6.0;
	col = mix(col, fog_color, f);

	// P8：色板 LUT 与 fog_color 都是 sRGB 编码值（Color.html / 手填 Color），
	// 而 ALBEDO 要的是线性值。缺这一步会让 Godot 输出阶段再做一次 linear→sRGB，
	// 于是夜色本应很暗的 #3C5C63 被二次提亮成灰白（实测 texel .235→显示 .52）。
	// 天空/云着色器用 source_color uniform，引擎已自动转线性；地形走纹理采样，
	// 必须在这里手动转。放在雾之后、调试之前：调试视图要的是原始色板值。
	col = pow(max(col, vec3(0.0)), vec3(2.2));

	// 调试可视化（正常渲染时 debug_view=0，零开销分支）
	if (debug_view == 1) col = debug_tint;                       // LOD 环着色
	else if (debug_view == 2) col = n * 0.5 + 0.5;               // 顶点法向
	else if (debug_view == 3) col = vec3(biome / 5.0);            // 色板索引灰度
	else if (debug_view == 4) col = vec3(patch * 0.5 + 0.5);     // 面片拼色/overdraw 密度
	else if (debug_view == 6) col = vec3(grass_mask);              // P5 草地覆盖
	else if (debug_view == 7) col = carpet_col;                    // P5 草皮底色调试
	else if (debug_view == 8) {                                    // 坡度可走性：绿=可走 红=过陡
		bool ok = n.y >= walk_cos;
		float steep = clamp((walk_cos - n.y) / max(walk_cos, 0.001), 0.0, 1.0);
		col = ok ? vec3(0.18, 0.78, 0.30) : mix(vec3(0.90, 0.80, 0.20), vec3(0.88, 0.16, 0.12), steep);
	}
	ALBEDO = col;
}
