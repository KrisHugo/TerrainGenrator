shader_type spatial;
render_mode unshaded, cull_back, fog_disabled, depth_draw_opaque;

// 卡通水面：低密度网格 + 3 个 Gerstner 风格正弦波，flat 刻面；
// 深度来自烘焙的海底高度纹理（不是屏幕空间折射），离散色带 + 图案泡沫。
// 菲涅尔只用来在"水体色"和"渐变天空色"之间切换，没有平面反射 RTT / GGX。
uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform vec3 water_shallow = vec3(0.42, 0.82, 0.78);
uniform vec3 water_mid = vec3(0.18, 0.52, 0.70);
uniform vec3 water_deep = vec3(0.13, 0.20, 0.42);
uniform vec3 foam_col = vec3(0.96, 0.98, 0.92);
uniform vec3 glitter_col = vec3(1.0, 0.95, 0.72);
uniform vec3 sky_col = vec3(0.94, 0.91, 0.82);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91); // sRGB 编码（与地形同一色带雾）
uniform vec3 cam_pos = vec3(0.0);
uniform float fog_near = 120.0;  // P0-1：默认值兜底，运行时由 ToonStyle 注入
uniform float fog_far = 880.0;
uniform float sea_level = 0.0;
uniform float depth_half = 1440.0;
uniform float wave_amp = 1.4;
uniform float time = 0.0;
uniform float near_patch = 1.0;
uniform float use_depth = 1.0;

varying vec3 v_wpos;
varying vec3 v_wnormal;
varying float v_crest;

// 整数位运算哈希：世界坐标 cell 达 1e3~1e4 量级，sin 哈希精度不足会让泡沫
// 出现规律同心圈；整数哈希确定性且贴地不游动。
float hash21(vec2 p) {
	uvec2 q = uvec2(ivec2(p)) * uvec2(374761393u, 668265263u);
	uint h = q.x ^ q.y;
	h = (h ^ (h >> 13u)) * 1274126177u;
	h ^= h >> 16u;
	return float(h & 0x00FFFFFFu) / 16777216.0;
}

void vertex() {
	vec2 p = VERTEX.xz;
	float w1 = sin(dot(p, vec2(0.017, 0.009)) + time * 0.85);
	float w2 = sin(dot(p, vec2(-0.011, 0.026)) + time * 1.15);
	float w3 = sin(dot(p, vec2(0.031, -0.019)) + time * 1.60);
	float crest = (w1 * 0.55 + w2 * 0.30 + w3 * 0.15) * near_patch;
	v_crest = crest;
	VERTEX.y += crest * wave_amp;
	// 解析偏导再量化：法线只取少数几档，波面呈现多边形刻面。
	vec2 grad = vec2(
		0.55 * 0.017 * cos(dot(p, vec2(0.017, 0.009)) + time * 0.85)
		- 0.30 * 0.011 * cos(dot(p, vec2(-0.011, 0.026)) + time * 1.15)
		+ 0.15 * 0.031 * cos(dot(p, vec2(0.031, -0.019)) + time * 1.60),
		0.55 * 0.009 * cos(dot(p, vec2(0.017, 0.009)) + time * 0.85)
		+ 0.30 * 0.026 * cos(dot(p, vec2(-0.011, 0.026)) + time * 1.15)
		- 0.15 * 0.019 * cos(dot(p, vec2(0.031, -0.019)) + time * 1.60)
	) * near_patch;
	grad = floor(grad * 90.0) / 90.0;
	vec3 wn = normalize(vec3(-grad.x, 1.0, -grad.y));
	v_wnormal = normalize((MODEL_MATRIX * vec4(wn, 0.0)).xyz);
	v_wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	// 海底高度：R 归一化到 [-4096, 4096]，G=1 表示该点有有效采样。
	vec2 duv = (v_wpos.xz - MODEL_MATRIX[3].xz) / (2.0 * depth_half) + 0.5;
	vec4 sd = texture(depth_tex, clamp(duv, 0.002, 0.998));
	float seabed = sd.r * 8192.0 - 4096.0;
	float depth = sea_level - seabed;
	if (sd.g < 0.5 || use_depth < 0.5) depth = 4096.0;

	// 深度 → 离散色带：浅滩青绿 / 中景湖蓝 / 深水靛蓝，硬过渡 + 亮岸线。
	vec3 col = water_deep;
	col = mix(col, water_mid, 1.0 - step(90.0, depth));
	col = mix(col, water_shallow, 1.0 - step(18.0, depth));
	float shore = (1.0 - step(4.0, depth)) * sd.g;
	col = mix(col, water_shallow * 1.12, shore);

	// 图案化泡沫：cell noise 白线圈 + 阈值化波峰，不用写实碎白沫。
	vec2 cell = floor(v_wpos.xz / 14.0);
	float cells = hash21(cell);
	float bubble = step(0.90, cells) * step(0.25, v_crest);
	float ring = step(0.94, cells) * step(2.0, depth) * (1.0 - step(18.0, depth));
	float foam = max(bubble, max(ring * 0.7, shore * step(0.72, hash21(cell * 0.5))));
	col = mix(col, foam_col, foam * near_patch * 0.85);

	// 阶梯 sun glitter：波峰处的小块亮片，不做连续高光衰减。
	float glint = step(0.72, v_crest) * step(0.93, hash21(floor(v_wpos.xz / 8.0) + 7.0));
	col = mix(col, glitter_col, glint * near_patch * 0.75);

	// 菲涅尔只切换天空色/水体色，并量化成 2 档。
	vec3 view_dir = normalize(cam_pos - v_wpos);
	float fres = 1.0 - abs(dot(view_dir, v_wnormal));
	col = mix(col, sky_col, step(0.62, fres) * 0.38 * near_patch);

	// 与地形一致的色带雾，远景融进天空色，藏掉海天一线。
	float dist = distance(v_wpos, cam_pos);
	float f = smoothstep(fog_near, fog_far, dist);
	f = floor(f * 6.0 + 0.5) / 6.0;
	col = mix(col, fog_color, f);

	ALBEDO = col;
}
