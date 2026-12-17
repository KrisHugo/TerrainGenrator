shader_type spatial;
#include "res://shaders/toon_common.gdshaderinc"
render_mode unshaded, cull_front, fog_disabled, depth_draw_opaque;

// Inverted hull 外轮廓：与本体共享同一套淡出与绕根旋转风摆（保持叶长不变）。
// 颜色也走同一 sRGB 调色空间与连续雾距，远处只剩与本体一致的雾色。
uniform float thickness = 0.05;
uniform vec3 ink = vec3(0.08, 0.10, 0.16);
uniform float sway = 0.0;
uniform float gust = 0.35;
uniform float fade_near = 120.0;
uniform float fade_mid = 380.0;
uniform float fade_far = 1100.0;
uniform vec3 cam_pos = vec3(0.0);
uniform vec2 decor_center = vec2(0.0);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform float is_grass = 1.0;

varying float v_lod;
varying vec2 v_world;
varying vec3 v_wpos;

void vertex() {
	vec4 ic = INSTANCE_CUSTOM;
	vec2 wxz = decor_center + ic.ba;
	v_world = wxz;
	float dist = distance(vec3(wxz.x, 0.0, wxz.y), vec3(cam_pos.x, 0.0, cam_pos.z));
	float variant = fract(ic.r * 7.31);
	bool grass = is_grass > 0.5;
	float piece = grass ? COLOR.r : 0.0;
	float piece_fade = 1.0;
	if (grass) {
		if (piece > 1.5)      piece_fade = 1.0 - smoothstep(fade_near, fade_mid, dist);
		else if (piece > 0.5) piece_fade = 1.0 - smoothstep(fade_mid, fade_far * 0.85, dist);
	}
	float vanish = 1.0 - smoothstep(fade_far * 0.85, fade_far, dist);
	float h_scale = grass ? piece_fade * vanish : 1.0;
	v_lod = !grass ? 0.0 : (dist < fade_near ? 0.0 : (dist < fade_mid ? 1.0 : 2.0));

	vec3 v = VERTEX;
	if (grass) {
		v.y *= h_scale;
		if (sway > 0.0 && h_scale > 0.02) {
			vec2 wd2 = wind_dir;
			if (dot(wd2, wd2) < 1e-4)
				wd2 = vec2(1.0, 0.0);
			wd2 = normalize(wd2);
			float proj = wxz.x * wd2.x + wxz.y * wd2.y;
			float gust_n = toon_vnoise(wxz / 150.0 + wd2 * time * 0.05);
			float phase = ic.r + proj * 0.0042 + time * 1.7;
			float wob = 0.5 + 0.5 * sin(phase);
			float v_root = clamp(VERTEX.y / 1.40, 0.0, 1.0);
			float angle_tip = sway * ic.g * (0.70 + gust * gust_n) * (0.85 + 0.30 * variant)
					* 2.4 * (0.88 + 0.24 * wob);
			angle_tip = clamp(angle_tip, 0.0, 1.45) * h_scale;
			float angle_v = angle_tip * pow(v_root, 1.20);
			v = toon_bend_rotate(v, vec3(0.0, 1.0, 0.0), wd2, angle_v);
		}
	}
	VERTEX = v + NORMAL * thickness * (is_grass > 0.5 ? max(vanish, 0.02) : 1.0);
	v_wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	float fog_k = smoothstep(fog_near, fog_far, distance(v_wpos, cam_pos));
	ALBEDO = toon_to_linear(mix(ink, fog_color, fog_k));
}
