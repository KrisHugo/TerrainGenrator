shader_type spatial;
// 赛璐璐云片（移植自 tennis/cloud_banks.gdshader 的新管线路径）。
//
// 几何由 CloudField.gd 程序化生成：平顶平底的横向云板，顶点色契约
//   R = 层 id(0/0.5/1) / G = 密度 / B = 轮廓距离 / A = 变体。
// 四色 cloud_light/shadow/haze/rim 来自 SkyLookModel.sample()，与天空同源，
// 因此"天最橙的仰角"就是"云最暖的仰角"，夜里 rim 自动收敛到月光色。
// 单频噪声侵蚀 + 窄阈值，轮廓靠顶点色 B 硬衰减，不用 fresnel 软描边。
render_mode blend_mix, depth_draw_never, cull_back, unshaded, fog_disabled;

uniform float time = 0.0;
uniform float coverage : hint_range(0.0, 1.0) = 0.42;
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform float wind_speed : hint_range(0.0, 20.0) = 1.0;

uniform vec3 cloud_light : source_color = vec3(0.98, 0.96, 0.90);
uniform vec3 cloud_shadow : source_color = vec3(0.62, 0.68, 0.80);
uniform vec3 cloud_haze : source_color = vec3(0.74, 0.85, 0.91);
uniform vec3 cloud_rim : source_color = vec3(1.0, 0.95, 0.85);
uniform vec3 sun_dir = vec3(-0.84, 0.32, -0.44);
uniform vec3 rim_dir = vec3(-0.84, 0.32, -0.44);
uniform float cloud_rim_energy : hint_range(0.0, 1.0) = 0.45;
uniform float bands : hint_range(0.0, 8.0) = 3.0;
uniform float band_soft : hint_range(0.01, 0.5) = 0.12;

// 三个深度带共用同一 shader：远带更厚更暗、近带更薄更透。
uniform float alpha_scale : hint_range(0.0, 1.0) = 1.0;
uniform float haze : hint_range(0.0, 1.0) = 0.0;

varying vec3 v_world;
varying vec3 v_normal_w;
varying vec4 v_tint;

void vertex() {
	vec4 wp = MODEL_MATRIX * vec4(VERTEX, 1.0);
	v_world = wp.xyz;
	v_normal_w = normalize(MODEL_NORMAL_MATRIX * NORMAL);
	v_tint = COLOR;
}

float hash31(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

float noise3(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	vec3 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(mix(hash31(i), hash31(i + vec3(1.0, 0.0, 0.0)), u.x),
			mix(hash31(i + vec3(0.0, 1.0, 0.0)), hash31(i + vec3(1.0, 1.0, 0.0)), u.x), u.y),
		mix(mix(hash31(i + vec3(0.0, 0.0, 1.0)), hash31(i + vec3(1.0, 0.0, 1.0)), u.x),
			mix(hash31(i + vec3(0.0, 1.0, 1.0)), hash31(i + vec3(1.0, 1.0, 1.0)), u.x), u.y),
		u.z);
}

// 与天空同一套口径：显示空间插值 + 有限层色阶。
vec3 to_srgb(vec3 c) { return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2)); }
vec3 to_lin(vec3 c) { return pow(max(c, vec3(0.0)), vec3(2.2)); }
vec3 mix_srgb(vec3 a, vec3 b, float t) {
	return to_lin(mix(to_srgb(a), to_srgb(b), clamp(t, 0.0, 1.0)));
}

void fragment() {
	vec3 n = normalize(v_normal_w);
	vec3 cam = INV_VIEW_MATRIX[3].xyz;

	// 风只推噪声场，不移动网格：远中近三层不会一起飘出画面。
	vec2 drift = wind_dir * (time * (0.10 + wind_speed * 0.016));
	vec3 q = vec3(v_world.x * 0.00075 + drift.x, v_world.y * 0.0011,
			v_world.z * 0.00075 + drift.y);

	float cov = clamp(coverage, 0.0, 1.0);
	float threshold = mix(0.76, 0.26, cov);

	// 单频低频侵蚀 + 窄阈值，只留抗锯齿所需的软边。
	float n1 = noise3(q * 0.55);
	float density = smoothstep(threshold - 0.035, threshold + 0.035,
			n1 + (v_tint.g - 0.5) * 0.36);
	// B=0 内部、B=1 轮廓：顶点色做硬边衰减。
	float edge = smoothstep(0.55, 0.95, v_tint.b);
	density *= mix(1.0, 0.82, edge);

	// 三档色阶由层 id 给出；太阳方向只加亮，不引入新色。
	float tier = floor(v_tint.r * 2.0 + 0.5) * 0.5;
	vec3 col = mix_srgb(cloud_shadow, cloud_light, clamp(tier, 0.0, 1.0));
	float key = smoothstep(-0.35, 0.80, dot(n, normalize(sun_dir)));
	col *= 0.90 + 0.14 * key;

	// 赛璐璐亮边：轮廓带 × 迎光面硬阶跃。cloud_rim 夜里是月光色，
	// 同一段代码白天出金边、夜里出银边。
	vec3 rd = normalize(rim_dir);
	vec2 nh = vec2(n.x, n.z);
	vec2 rh = vec2(rd.x, rd.z);
	float facing = 0.5 + 0.5 * dot(normalize(nh + vec2(0.0001)),
			normalize(rh + vec2(0.0001)));
	float lit = step(0.35, facing);
	float rim_w = edge * lit * cloud_rim_energy * 0.75;
	col = mix_srgb(col, min(cloud_rim * 1.7, vec3(1.0)), clamp(rim_w, 0.0, 1.0));

	// 远带自己做空气透视，色来自 SkyLookModel 的雾色，不吃环境雾。
	float dist = length(cam - v_world);
	float haze_t = clamp((dist - 3000.0) / 20000.0, 0.0, 1.0) * haze;
	col = mix_srgb(col, cloud_haze, haze_t * 0.42);

	float a = density * alpha_scale * (0.28 + 0.72 * cov);
	if (a < 0.015)
		discard;
	ALBEDO = col;
	ALPHA = clamp(a, 0.0, 0.96);
}
