shader_type spatial;
render_mode unshaded, cull_back, fog_disabled, depth_draw_opaque;

// 卡通地形（CPU 网格回退路径）。顶点色 rgb=群系色，a=群系 id；无需高度纹理。
uniform sampler2D palette_tex : filter_nearest, repeat_disable;
uniform vec3 sun_dir = vec3(-0.72, 0.45, -0.52);
uniform vec3 cam_pos = vec3(0.0);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 900.0;
uniform float fog_far = 900000.0;
uniform float sea_level = 0.0;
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
uniform float time = 0.0;
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform float carpet_strength = 0.42;
uniform float carpet_scale = 1.9;
uniform float carpet_fade = 520.0;
// 调试可视化：0=正常 1=LOD环着色 2=法向 3=色板索引 4=斑驳密度 6=草地覆盖
uniform int debug_view = 0;
uniform vec3 debug_tint = vec3(1.0, 0.0, 0.0);
uniform float cell_size = 22.5;
uniform float walk_cos = 0.643;

varying vec3 v_wpos;
varying vec3 v_wnormal;
varying vec3 v_col;
varying float v_biome;

// 整数位运算哈希：世界坐标达 1e4~1e5 量级时，sin(dot(p,·)) 在 mediump 下
// 精度丢失，坡面出现同心圆纹。整数哈希全程精确、确定性，不受坐标量级影响。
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
	float ndl = clamp(dot(n, sun) * 0.5 + 0.5, 0.0, 1.0);
	vec3 qn = normalize(floor(n * 6.0 + 0.5) / 6.0);
	float facet_ndl = clamp(dot(qn, sun) * 0.5 + 0.5, 0.0, 1.0);
	// 连续低频斑驳（世界空间 95m 尺度），不再用屏幕 dither 或 floor(cell) 点描。
	// 全程连续 → 相机移动/LOD 切换都不会出现格子跳变或同心圆。
	float patch = vnoise(v_wpos.xz / 95.0) * 2.0 - 1.0;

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

	float h01 = clamp((v_wpos.y / max(vex, 0.001) - sea_level) / 1400.0, 0.0, 1.0);
	float hb = smoothstep(0.27, 0.34, h01) * 0.5 + smoothstep(0.61, 0.68, h01) * 0.5;
	col *= 0.92 + 0.11 * hb;
	float slope = 1.0 - abs(n.y);
	col = mix(col, palette_color(5.0, 1), smoothstep(0.38, 0.52, slope) * 0.55);

	// 世界空间低频色块：同一片草地 2~3 档绿，不沿气候等值线切成密集条纹。
	float tone = vnoise(v_wpos.xz / 160.0 + vec2(3.7, -1.3));
	float tq = smoothstep(0.24, 0.36, tone) * 0.5 + smoothstep(0.60, 0.72, tone) * 0.5;
	float ratio = 0.93 + 0.11 * tq;
	float src_l = dot(v_col, vec3(0.3333));
	float pal_l = max(dot(mid, vec3(0.3333)), 0.02);
	ratio *= mix(1.0, clamp(src_l / pal_l, 0.85, 1.15), 0.20);
	float dist = distance(v_wpos, cam_pos);
	col *= mix(1.0, ratio, tint_strength * lod_fade);
	float face_fade = 1.0 - smoothstep(180.0, 1000.0, dist);
	col *= 1.0 + patch * jitter_strength * 2.0 * lod_fade * face_fade;

	// P5 连片草皮：与 GPU 位移路径同源，只作用于草地群系。
	float grass_mask = 1.0 - smoothstep(0.25, 0.75, abs(biome - 1.0));
	float carpet_near = 1.0 - smoothstep(carpet_fade * 0.35, carpet_fade, dist);
	// 静态低频世界空间色块（GPU/CPU 两条路径同式）；地面不随时间滚动。
	vec2 cuv = v_wpos.xz * carpet_scale;
	float strands = vnoise(cuv + vec2(3.7, -1.3));
	float band_c = smoothstep(0.42, 0.58, strands);
	vec3 carpet_dark = palette_color(1.0, 0);
	vec3 carpet_mid = palette_color(1.0, 1);
	vec3 carpet_bright = palette_color(1.0, 2);
	vec3 carpet_col = mix(carpet_dark, carpet_mid, smoothstep(0.20, 0.52, strands));
	carpet_col = mix(carpet_col, carpet_bright, smoothstep(0.58, 0.82, strands));
	// P8：移除 pow(1.55) 反 gamma hack，色板统一在片元末尾转线性（与 GPU 路径同式）。
	col = mix(col, carpet_col, grass_mask * min(carpet_strength, 0.6) * carpet_near);
	col += vec3(0.02, 0.03, 0.01) * band_c * grass_mask * carpet_strength * carpet_near;

	float gnoise = vnoise(v_wpos.xz / 32.0 + vec2(11.0, 7.0));
	float glint = smoothstep(0.84, 0.92, ndl) * smoothstep(0.62, 0.74, gnoise);
	col += vec3(0.14, 0.12, 0.08) * glint * lod_fade;

	float f = smoothstep(fog_near, fog_far, dist);
	float lowland = 1.0 - smoothstep(sea_level + 60.0, sea_level + 1100.0, v_wpos.y);
	f = clamp(f * (1.0 + 0.5 * lowland), 0.0, 1.0);
	f = floor(f * 6.0 + 0.5) / 6.0;
	col = mix(col, fog_color, f);
	// P8：与 GPU 位移路径同式——色板/雾色是 sRGB 编码值，ALBEDO 要线性值，
	// 输出阶段会再做 linear→sRGB；不转则夜色被二次提亮成灰白。
	col = pow(max(col, vec3(0.0)), vec3(2.2));
	// 调试可视化（正常渲染时 debug_view=0，零开销分支）
	if (debug_view == 1) col = debug_tint;                       // LOD 环着色
	else if (debug_view == 2) col = n * 0.5 + 0.5;               // 顶点法向
	else if (debug_view == 3) col = vec3(biome / 5.0);            // 色板索引灰度
	else if (debug_view == 4) col = vec3(patch * 0.5 + 0.5);     // 面片拼色/overdraw 密度
	else if (debug_view == 6) col = vec3(grass_mask);              // P5 草地覆盖
	else if (debug_view == 7) col = carpet_col;                    // P5 草皮底色调试
	else if (debug_view == 8) {
		bool ok = n.y >= walk_cos;
		float steep = clamp((walk_cos - n.y) / max(walk_cos, 0.001), 0.0, 1.0);
		col = ok ? vec3(0.18, 0.78, 0.30) : mix(vec3(0.90, 0.80, 0.20), vec3(0.88, 0.16, 0.12), steep);
	}
	ALBEDO = col;
}
