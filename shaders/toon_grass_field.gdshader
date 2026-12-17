shader_type spatial;
#include "res://shaders/toon_common.gdshaderinc"
render_mode cull_disabled, fog_disabled, depth_draw_opaque, ambient_light_disabled;

// P5 连片草地（外部高密度草海关闭时的回退层）：与草海/地形共用同一色场、
// 同一受光+真阴影+云影+雾链路；风绕根部旋转压倒，保持叶长不变。
uniform vec3 root_color = vec3(0.38, 0.52, 0.35);
uniform vec3 tip_color = vec3(0.72, 0.79, 0.44);
uniform vec3 dry_color = vec3(0.78, 0.64, 0.42);
uniform vec3 alt_root = vec3(0.30, 0.48, 0.26);
uniform vec3 alt_tip = vec3(0.66, 0.82, 0.34);
uniform vec3 shadow_color = vec3(0.26, 0.30, 0.48);
uniform vec3 ao_color = vec3(0.18, 0.24, 0.42);
uniform vec3 grass_shadow_pal = vec3(0.29, 0.33, 0.49);
uniform vec3 sun_dir = vec3(0.246, 0.848, -0.469);
uniform vec3 cam_pos = vec3(0.0);
uniform vec2 field_center = vec2(0.0);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform float sway = 0.30;
uniform float gust = 0.50;
uniform float fade_near = 85.0;
uniform float fade_mid = 150.0;
uniform float fade_far = 175.0;
uniform float blade_count = 36.0;
uniform float grass_field_height = 0.68;
uniform int map_seed = 1;
uniform int debug_view = 0;

uniform float hurricane_on = 1.0;
uniform float hurricane_period = 54.0;
uniform float hurricane_peak = 0.10;
uniform float hurricane_strength = 2.6;
uniform float hurricane_wavelength = 42.0;
uniform float hurricane_speed = 26.0;

varying vec3 v_wn;
varying float v_root;
varying float v_blade;
varying float v_tint;
varying float v_layer;
varying float v_variant;
varying vec2 v_world;
varying vec3 v_wpos;
varying float v_wind;

void vertex() {
	vec4 ic = INSTANCE_CUSTOM;
	vec2 wxz = field_center + ic.ba;
	v_world = wxz;
	float dist = distance(vec3(wxz.x, 0.0, wxz.y), vec3(cam_pos.x, 0.0, cam_pos.z));

	v_blade = COLOR.r;
	v_root = clamp(VERTEX.y / max(grass_field_height, 0.001), 0.0, 1.0);
	v_tint = toon_hash21(floor(wxz / 42.0));
	v_variant = fract(ic.r * 7.31);

	float layer = 1.0;
	float q = v_blade / max(blade_count - 1.0, 1.0);
	if (q > 0.62)      layer = 1.0 - smoothstep(fade_near, fade_mid, dist);
	else if (q > 0.30) layer = 1.0 - smoothstep(fade_mid * 0.82, fade_far * 0.92, dist);
	float edge = 1.0 - smoothstep(fade_far * 0.72, fade_far, dist);
	float vanish = 1.0 - smoothstep(fade_far * 0.86, fade_far, dist);
	float h_scale = clamp(layer * edge * vanish, 0.0, 1.0);
	v_layer = h_scale;

	vec2 wd2 = wind_dir;
	if (dot(wd2, wd2) < 1e-4)
		wd2 = vec2(1.0, 0.0);
	wd2 = normalize(wd2);

	if (h_scale < 0.01) {
		VERTEX = vec3(0.0, -100.0, 0.0);
		v_wind = 0.0;
		v_wpos = vec3(wxz.x, -100.0, wxz.y);
		v_wn = vec3(0.0, 1.0, 0.0);
	} else {
		float proj = wxz.x * wd2.x + wxz.y * wd2.y;
		float gust_n = toon_vnoise(wxz / 150.0 + wd2 * time * 0.05);
		float phase = ic.r + proj * 0.0042 + time * 1.7 + COLOR.b * TAU;
		float wobble = 0.5 + 0.5 * sin(phase);
		// 弯折角（弧度）：常态风中小幅摆动；飓风峰值把草压倒到近地面（上限 86°）。
		float bend = sway * ic.g * (0.62 + gust * gust_n) * (0.85 + 0.30 * v_variant);
		bend *= 0.92 + 0.16 * wobble;
		if (hurricane_on > 0.5) {
			float cyc = floor(time / max(hurricane_period, 1.0));
			float lt = fract(time / max(hurricane_period, 1.0));
			float h1 = fract(sin(cyc * 127.1 + 3.7) * 43758.5453);
			float h2 = fract(sin(cyc * 127.1 + 7.4) * 43758.5453);
			float fire = step(0.52, h1);
			float pk = 0.28 + 0.44 * fract(sin(cyc * 127.1 + 19.0) * 43758.5453);
			float dt = (lt - pk) / max(hurricane_peak, 0.01);
			float env = exp(-dt * dt * 2.2);
			float front = sin((proj / max(hurricane_wavelength, 1.0)
				- time * hurricane_speed / max(hurricane_wavelength, 1.0)) * TAU);
			float band = smoothstep(0.05, 0.85, front);
			bend += hurricane_strength * fire * env * band
				* (0.75 + 0.5 * h2) * 0.46;
		}
		bend = clamp(bend, 0.0, 1.50);
		float angle_v = bend * pow(clamp(VERTEX.y / max(grass_field_height, 0.001), 0.0, 1.0), 1.20);
		v_wind = bend;
		vec3 v = toon_bend_rotate(VERTEX, vec3(0.0, 1.0, 0.0), wd2, angle_v);
		VERTEX = v;
		v_wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
		v_wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	}
}

void fragment() {
	// 与地形草层 / 草海共用同一世界坐标色场。
	vec3 base = toon_grass_col(v_world, root_color, tip_color, dry_color,
			map_seed, time, wind_dir, toon_bayer4(FRAGCOORD.xy));
	float hgrad = smoothstep(0.02, 0.92, v_root);
	vec3 col = base * mix(0.91, 1.18, hgrad);
	col *= mix(0.93, 1.07, v_tint);
	col *= mix(0.95, 1.05, fract(v_blade * 0.37));
	// 与地表草色衔接：根部向冷暗 AO 轻压一档。
	col = mix(col * 0.82, col, smoothstep(0.0, 0.20, v_root));
	col *= 1.0 - 0.10 * smoothstep(0.35, 1.35, v_wind);

	vec3 key = toon_key_dir(normalize(sun_dir));
	float ndl = clamp(dot(normalize(v_wn), key) * 0.5 + 0.5, 0.0, 1.0);
	float b1 = smoothstep(0.58, 0.62, ndl);
	col *= 0.95 + 0.08 * b1;

	vec3 col_shade = toon_shade_of(col, grass_shadow_pal);
	float fog_k = smoothstep(fog_near, fog_far, distance(v_wpos, cam_pos));
	vec3 packed_albedo;
	vec3 packed_emission;
	toon_pack_colors(col, col_shade, fog_color, fog_k, packed_albedo, packed_emission);
	ALBEDO = packed_albedo;
	EMISSION = packed_emission;
	SPECULAR = 0.0;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;

	if (debug_view == 6) {
		ALBEDO = vec3(0.0);
		EMISSION = vec3(v_layer, v_tint, v_blade / max(blade_count - 1.0, 1.0));
	}
}

void light() {
	float vis = clamp(ATTENUATION, 0.0, 1.0)
			* toon_cloud_shadow(v_wpos, sun_dir, time);
	DIFFUSE_LIGHT += LIGHT_COLOR * vis * TOON_LIGHT_GAIN;
}
