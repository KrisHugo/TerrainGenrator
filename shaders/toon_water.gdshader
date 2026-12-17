shader_type spatial;
#include "res://shaders/toon_common.gdshaderinc"
render_mode cull_back, fog_disabled, depth_draw_opaque, ambient_light_disabled;

// 卡通水面：低密度网格 + 3 个 Gerstner 风格正弦波，flat 刻面；
// 深度来自烘焙的海底高度纹理（不是屏幕空间折射），离散色带 + 图案泡沫。
// 与地形/草/树石共用同一受光链路：真方向光阴影 × 云影、同一雾色/雾距、同一暗部配方。
uniform sampler2D depth_tex : filter_linear, repeat_disable;
uniform sampler2D palette_tex : filter_nearest, repeat_disable;
uniform vec3 water_shallow = vec3(0.42, 0.82, 0.78);
uniform vec3 water_mid = vec3(0.18, 0.52, 0.70);
uniform vec3 water_deep = vec3(0.13, 0.20, 0.42);
uniform vec3 foam_col = vec3(0.96, 0.98, 0.92);
uniform vec3 glitter_col = vec3(1.0, 0.95, 0.72);
uniform vec3 sky_col = vec3(0.94, 0.91, 0.82);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform vec3 sun_dir = vec3(0.246, 0.848, -0.469);
uniform vec3 cam_pos = vec3(0.0);
uniform float fog_near = 70.0;
uniform float fog_far = 620.0;
uniform float sea_level = 0.0;
uniform float depth_half = 1440.0;
uniform float wave_amp = 1.4;
uniform float near_patch = 1.0;
uniform float use_depth = 1.0;

varying vec3 v_wpos;
varying vec3 v_wnormal;
varying float v_crest;

vec3 palette_color(float biome, int row) {
	float b = clamp(floor(biome + 0.5), 0.0, 5.0);
	vec2 uv = vec2((b + 0.5) / 6.0, (float(row) + 0.5) / 3.0);
	return texture(palette_tex, uv).rgb;
}

void vertex() {
	vec2 p = VERTEX.xz;
	float w1 = sin(dot(p, vec2(0.017, 0.009)) + time * 0.85);
	float w2 = sin(dot(p, vec2(-0.011, 0.026)) + time * 1.15);
	float w3 = sin(dot(p, vec2(0.031, -0.019)) + time * 1.60);
	float crest = (w1 * 0.55 + w2 * 0.30 + w3 * 0.15) * near_patch;
	v_crest = crest;
	VERTEX.y += crest * wave_amp;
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
	vec2 duv = (v_wpos.xz - MODEL_MATRIX[3].xz) / (2.0 * depth_half) + 0.5;
	vec4 sd = texture(depth_tex, clamp(duv, 0.002, 0.998));
	float seabed = sd.r * 8192.0 - 4096.0;
	float depth = sea_level - seabed;
	if (sd.g < 0.5 || use_depth < 0.5) depth = 4096.0;

	// 深度 → 离散色带（全部为 sRGB 调色空间，末尾统一转线性打包）。
	vec3 col = water_deep;
	col = mix(col, water_mid, 1.0 - step(90.0, depth));
	col = mix(col, water_shallow, 1.0 - step(18.0, depth));
	float shore = (1.0 - step(4.0, depth)) * sd.g;
	col = mix(col, water_shallow * 1.12, shore);

	// 岸线泡沫 + 细碎花边 + 波峰浮沫。
	float shore_n = toon_vnoise(v_wpos.xz * 0.15 + vec2(3.1, 7.7));
	float shore_lace = toon_vnoise(v_wpos.xz * 0.62 + vec2(1.3, 4.9));
	float shore_w = 1.1 + 1.7 * shore_n;
	float shore_band = (1.0 - step(shore_w, depth)) * sd.g;
	float foam = shore_band * smoothstep(0.38, 0.66, shore_lace);
	float crest_n = toon_vnoise(v_wpos.xz * 0.42 + vec2(4.0, 2.0) + vec2(time * 0.05, 0.0));
	float crest_foam = smoothstep(0.66, 0.78, crest_n) * step(0.86, v_crest);
	foam = max(foam, crest_foam * 0.65);
	col = mix(col, foam_col, clamp(foam * near_patch * 0.82, 0.0, 1.0));

	// 阶梯 sun glitter：波峰处的小块亮片。
	float glint = step(0.72, v_crest) * step(0.93, toon_vnoise(v_wpos.xz * 0.27 + vec2(7.0, 1.0)));
	col = mix(col, glitter_col, glint * near_patch * 0.75);

	// 菲涅尔：掠射角切换天空色（量化两档，保持风格化）。
	vec3 view_dir = normalize(cam_pos - v_wpos);
	float fres = 1.0 - abs(dot(view_dir, normalize(v_wnormal)));
	col = mix(col, sky_col, step(0.52, fres) * 0.30 * near_patch);

	// 统一暗部配方：与地形真阴影/草影同一比例与色相（海洋群系 shadow 色）。
	vec3 pal_sh = palette_color(0.0, 0);
	vec3 col_shade = mix(col * 0.64, pal_sh * 0.50, 0.24);

	float dist = distance(v_wpos, cam_pos);
	float f = smoothstep(fog_near, fog_far, dist);
	vec3 packed_albedo;
	vec3 packed_emission;
	toon_pack_colors(col, col_shade, fog_color, f, packed_albedo, packed_emission);
	ALBEDO = packed_albedo;
	EMISSION = packed_emission;
	SPECULAR = 0.0;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
}

void light() {
	float vis = clamp(ATTENUATION, 0.0, 1.0)
			* toon_cloud_shadow(v_wpos, sun_dir, time);
	DIFFUSE_LIGHT += LIGHT_COLOR * vis * TOON_LIGHT_GAIN;
}
