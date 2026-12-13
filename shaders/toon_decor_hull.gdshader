shader_type spatial;
render_mode unshaded, cull_front, fog_disabled, depth_draw_opaque;

// Inverted hull 外轮廓（A2/A4）：必须与本体共享同一套淡出与风摆，
// 否则远处本体塌平了只剩一圈空描边。INSTANCE_CUSTOM 打包同主 shader：
// r=相位 g=摆幅 b=世界X偏移 a=世界Z偏移。
uniform float thickness = 0.05;
uniform vec3 ink : source_color = vec3(0.08, 0.10, 0.16);
uniform float time = 0.0;
uniform float sway = 0.0;
uniform float gust = 0.35;
uniform float fade_near = 120.0;
uniform float fade_mid = 380.0;
uniform float fade_far = 1100.0;
uniform vec3 cam_pos = vec3(0.0);
uniform vec2 decor_center = vec2(0.0);
// P0-1：外壳也要随距离收敛，否则远处本体雾化后只剩一圈黑边描线。
uniform vec3 fog_color : source_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform float is_grass = 1.0;

varying float v_lod;
varying vec2 v_world;

float hash21(vec2 p) {
	uvec2 q = uvec2(ivec2(p)) * uvec2(374761393u, 668265263u);
	uint h = q.x ^ q.y;
	h = (h ^ (h >> 13u)) * 1274126177u;
	h ^= h >> 16u;
	return float(h & 0x00FFFFFFu) / 16777216.0;
}

float vnoise(vec2 p) {
	vec2 i = floor(p); vec2 f = fract(p); f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
	           mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x), f.y);
}

void vertex() {
	vec4 ic = INSTANCE_CUSTOM;
	vec2 wxz = decor_center + ic.ba;
	v_world = wxz;
	float dist = distance(vec3(wxz.x, 0.0, wxz.y), vec3(cam_pos.x, 0.0, cam_pos.z));
	float variant = fract(ic.r * 7.31);
	float piece = is_grass > 0.5 ? COLOR.r : 0.0;
	float piece_fade = 1.0;
	if (is_grass > 0.5) {
		if (piece > 1.5)      piece_fade = 1.0 - smoothstep(fade_near, fade_mid, dist);
		else if (piece > 0.5) piece_fade = 1.0 - smoothstep(fade_mid, fade_far * 0.85, dist);
	}
	float vanish = 1.0 - smoothstep(fade_far * 0.85, fade_far, dist);
	float h_scale = piece_fade * vanish;
	v_lod = is_grass < 0.5 ? 0.0 : (dist < fade_near ? 0.0 : (dist < fade_mid ? 1.0 : 2.0));

	vec3 v = VERTEX;
	v.y *= h_scale;
	if (sway > 0.0 && h_scale > 0.001) {
		float hf = max(VERTEX.y, 0.0);
		float proj = wxz.x * wind_dir.x + wxz.y * wind_dir.y;
		float gust_n = vnoise(wxz / 150.0 + wind_dir * time * 0.05);
		float phase = ic.r + proj * 0.0042 + time * 1.7;
		float a = sway * ic.g * (0.7 + gust * gust_n) * hf * (0.85 + 0.3 * variant) * h_scale;
		v.x += wind_dir.x * sin(a) * hf;
		v.z += wind_dir.y * sin(a) * hf;
		v.y = cos(a) * VERTEX.y * h_scale;
	}
	// 壳随塌平一起收缩：厚度乘 vanish，避免远处剩空描边圈。
	VERTEX = v + NORMAL * thickness * max(vanish, 0.02);
}

void fragment() {
	float fog_k = smoothstep(fog_near, fog_far,
			distance(v_world, cam_pos.xz));
	fog_k = floor(fog_k * 6.0 + 0.5) / 6.0;
	ALBEDO = mix(ink, fog_color, fog_k);
}
