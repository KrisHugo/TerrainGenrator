shader_type spatial;
#include "res://shaders/toon_common.gdshaderinc"
render_mode cull_back, fog_disabled, ambient_light_disabled;

// 装饰几何（树 / 石 / 稀疏草）统一着色：
// - 树/石：地形色板三阶（forest=2 / rock=5）按统一刻面 key 选色，受真实方向光阴影与云影，
//          与地形/水/草共用同一暗部配方、同一雾与打包路径。
// - 稀疏草：与 L3 地表草层 / 草海共用 toon_grass_col 色场；顶点风绕根部旋转压倒。
// INSTANCE_CUSTOM：r=相位 g=摆幅 b=世界 X 偏移 a=世界 Z 偏移（decor_center 固定为实例原点）。
uniform sampler2D palette_tex : filter_nearest, repeat_disable;
uniform float biome_id = 2.0;
uniform vec3 lit_color = vec3(0.62, 0.78, 0.40);
uniform vec3 shadow_color = vec3(0.26, 0.30, 0.48);
uniform vec3 ao_color = vec3(0.26, 0.30, 0.48);
uniform vec3 tip_color = vec3(0.74, 0.86, 0.36);
uniform vec3 alt_lit = vec3(0.58, 0.72, 0.46);
uniform vec3 alt_tip = vec3(0.68, 0.82, 0.38);
uniform vec3 root_color = vec3(0.38, 0.52, 0.35);
uniform vec3 dry_color = vec3(0.78, 0.64, 0.42);
uniform vec3 grass_shadow_pal = vec3(0.29, 0.33, 0.49);
uniform int map_seed = 1;
uniform vec3 sun_dir = vec3(0.246, 0.848, -0.469);
uniform vec3 cam_pos = vec3(0.0);
uniform vec2 decor_center = vec2(0.0);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform float sway = 0.0;
uniform float gust = 0.35;
uniform float fade_near = 120.0;
uniform float fade_mid = 380.0;
uniform float fade_far = 1100.0;
uniform float alpha_edge = 0.82;
uniform int debug_view = 0;
uniform float is_grass = 1.0;

varying vec3 v_wn;
varying vec3 v_wpos;
varying float v_tint;
varying float v_root;
varying float v_lod;
varying float v_piece;
varying float v_side;
varying vec2 v_world;
varying float v_wind;
varying float v_trunk;
varying float v_variant;

vec3 palette_color(float biome, int row) {
	float b = clamp(floor(biome + 0.5), 0.0, 5.0);
	vec2 uv = vec2((b + 0.5) / 6.0, (float(row) + 0.5) / 3.0);
	return texture(palette_tex, uv).rgb;
}

void vertex() {
	vec4 ic = INSTANCE_CUSTOM;
	vec2 wxz = decor_center + ic.ba;
	v_world = wxz;
	float dist = distance(vec3(wxz.x, 0.0, wxz.y), vec3(cam_pos.x, 0.0, cam_pos.z));
	float variant = fract(ic.r * 7.31);
	v_variant = variant;
	v_tint = toon_hash21(floor(wxz / 40.0));
	bool grass = is_grass > 0.5;
	v_piece = grass ? COLOR.r : 0.0;
	v_side = grass ? COLOR.g : 0.0;
	v_trunk = (!grass && COLOR.r < 0.5) ? 1.0 : 0.0;
	if (grass) {
		v_root = clamp(VERTEX.y / 1.40, 0.0, 1.0);
	} else {
		v_root = clamp(VERTEX.y, 0.0, 1.0);
	}
	v_wind = 0.0;

	float piece_fade = 1.0;
	if (grass) {
		if (v_piece > 1.5)      piece_fade = 1.0 - smoothstep(fade_near, fade_mid, dist);
		else if (v_piece > 0.5) piece_fade = 1.0 - smoothstep(fade_mid, fade_far * 0.85, dist);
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
			float angle_tip = sway * ic.g * (0.70 + gust * gust_n) * (0.85 + 0.30 * variant)
					* 2.4 * (0.88 + 0.24 * wob);
			angle_tip = clamp(angle_tip, 0.0, 1.45) * h_scale;
			float angle_v = angle_tip * pow(v_root, 1.20);
			v_wind = angle_tip;
			v = toon_bend_rotate(v, vec3(0.0, 1.0, 0.0), wd2, angle_v);
		}
	}
	VERTEX = v;
	v_wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	vec3 col;
	vec3 pal_sh;
	if (is_grass > 0.5) {
		vec3 base = toon_grass_col(v_world, root_color, tip_color, dry_color,
				map_seed, time, wind_dir, 0.5);
		float hgrad = smoothstep(0.0, 0.90, v_root);
		col = base * mix(0.91, 1.18, hgrad);
		col *= mix(0.93, 1.07, v_tint);
		col *= 1.0 - 0.10 * smoothstep(0.35, 1.35, v_wind);
		// 保持 LOD 层的叶宽渐细（中远景削窄）。
		float clip_edge = mix(1.0, alpha_edge, clamp(v_lod / 2.0, 0.0, 1.0));
		if (abs(v_side) > clip_edge) discard;
		pal_sh = grass_shadow_pal;
	} else {
		vec3 sh0 = palette_color(biome_id, 0);
		vec3 sh1 = palette_color(biome_id, 1);
		vec3 sh2 = palette_color(biome_id, 2);
		vec3 n = normalize(v_wn);
		vec3 key = toon_key_dir(normalize(sun_dir));
		float ndl = clamp(dot(n, key) * 0.5 + 0.5, 0.0, 1.0);
		float b1 = smoothstep(0.58, 0.62, ndl);
		float b2 = smoothstep(0.78, 0.82, ndl);
		col = mix(mix(sh0, sh1, b1), sh2, b2);
		if (v_trunk > 0.5) {
			// 树干比树冠暗一档，仍走同一色板/暗部配方。
			col = mix(col * 0.72, sh0 * 0.82, 0.35);
		}
		// 世界空间低频明暗扰动，避免同色板整片同亮度。
		col *= mix(0.94, 1.06, v_tint);
		pal_sh = sh0;
	}
	vec3 col_shade = toon_shade_of(col, pal_sh);
	float dist = distance(v_wpos, cam_pos);
	float fog_k = smoothstep(fog_near, fog_far, dist);
	vec3 packed_albedo;
	vec3 packed_emission;
	toon_pack_colors(col, col_shade, fog_color, fog_k, packed_albedo, packed_emission);
	ALBEDO = packed_albedo;
	EMISSION = packed_emission;
	SPECULAR = 0.0;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	if (debug_view == 5) {
		ALBEDO = vec3(0.0);
		EMISSION = vec3(v_lod / 2.0, v_tint, v_piece / 2.0);
	}
}

void light() {
	float vis = clamp(ATTENUATION, 0.0, 1.0)
			* toon_cloud_shadow(v_wpos, sun_dir, time);
	DIFFUSE_LIGHT += LIGHT_COLOR * vis * TOON_LIGHT_GAIN;
}
