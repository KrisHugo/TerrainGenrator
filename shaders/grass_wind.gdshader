shader_type spatial;
#include "res://shaders/toon_common.gdshaderinc"
render_mode cull_disabled, depth_prepass_alpha, ambient_light_disabled, fog_disabled;

// 高密度草海（GrassScatter）统一着色器：
// - 顶点：解析草场 + 逐株姿态；风绕根部把草叶压倒（Rodrigues 旋转，保持叶长不变），
//         大风/飓风时草被吹倒压向地面，不再被水平位移拉长。
// - 片元：与地表草地层共用 toon_grass_col 色场；与地形/水/树石共用同一雾、同一暗部配方、
//         同一两色打包；light() 统一吃真方向光阴影 × 云影。

// ---- 逐株数据（由 GrassScatter 写入 MultiMesh.INSTANCE_CUSTOM）----
// r = 逐株相位种子，g = 色调变体，b/a = 绝对世界 XZ。
uniform vec3 wind_direction = vec3(0.82, -0.15, 0.57);
uniform float wind_strength = 0.44;
uniform float gust_wavelength = 15.0;
uniform float gust_speed = 1.6;
uniform float gust_strength = 0.78;
uniform float gust_dir_variance = 0.55;
uniform float jitter_speed = 15.0;
uniform float jitter_strength = 0.30;
uniform float stiffness = 0.16;
uniform float wind_enabled = 1.0;
uniform float time_override = -1.0;
// P9 偶发飓风
uniform float hurricane_on = 1.0;
uniform float hurricane_period = 54.0;
uniform float hurricane_peak = 0.10;
uniform float hurricane_strength = 2.6;
uniform float hurricane_wavelength = 42.0;
uniform float hurricane_speed = 26.0;

// ---- 配色 / 光照（颜色全部为 sRGB 调色空间，与地形色板一致）----
uniform vec3 root_color = vec3(0.38, 0.52, 0.35);
uniform vec3 tip_color = vec3(0.72, 0.79, 0.44);
uniform vec3 dry_color = vec3(0.78, 0.64, 0.42);
uniform vec3 grass_shadow_pal = vec3(0.29, 0.33, 0.49);
uniform float dry_amount = 0.35;
uniform float noise_scale = 0.09;
uniform float ao_strength = 0.45;
uniform int map_seed = 1;
uniform float terrain_normal_blend = 0.75;
uniform vec3 sun_dir = vec3(0.246, 0.848, -0.469);
uniform vec3 fog_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform float far_dist = 100.0;

// ---- LOD 档位 / 相机 ----
uniform int lod_tier = 0;
uniform vec2 field_origin = vec2(0.0);
uniform vec3 cam_pos = vec3(0.0);

// ---- P10 GPU 常驻环带 ----
uniform float gpu_mode = 0.0;
uniform int gpu_seed = 1337;
uniform float gpu_tile = 8.0;
uniform vec2 gpu_cam_cell = vec2(0.0, 0.0);
uniform sampler2D gpu_grid_tex : filter_nearest, repeat_disable;
uniform sampler2D gpu_ring_tex : filter_nearest, repeat_disable;
uniform sampler2D gpu_perm_tex : filter_nearest, repeat_disable;
uniform int gpu_stride = 1;
uniform int gpu_seats = 1600;
uniform int gpu_ring_cells = 25;
uniform vec2 gpu_grid_origin = vec2(0.0, 0.0);
uniform vec2 gpu_grid_inv = vec2(1.0, 1.0);
uniform float gpu_grid_n = 2.0;

// 兼容旧参数名（着色器内部不再直接使用，保留避免旧材质写入告警/工具参数检查失败）
uniform float sss_strength = 0.45;
uniform float self_shadow_strength = 0.28;
uniform float self_shadow_scale = 0.21;
uniform float self_shadow_sway = 0.42;
uniform float fresnel_strength = 0.28;
uniform float fresnel_power = 4.0;
uniform vec3 shadow_ratio = vec3(0.31, 0.30, 0.49);
uniform vec3 rim_color = vec3(1.0, 0.86, 0.52);

varying float v_h;
varying float v_tint;
varying float v_btint;
varying vec2 v_world;
varying float v_wind;
varying vec3 v_wpos;
varying vec3 v_wn;

float hash21_legacy(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float noise2(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	float a = hash21_legacy(i);
	float b = hash21_legacy(i + vec2(1.0, 0.0));
	float c = hash21_legacy(i + vec2(0.0, 1.0));
	float d = hash21_legacy(i + vec2(1.0, 1.0));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float fbm(vec2 p) {
	float v = 0.0;
	float a = 0.5;
	mat2 rot = mat2(vec2(0.80, 0.60), vec2(-0.60, 0.80));
	for (int i = 0; i < 4; i++) {
		v += a * noise2(p);
		p = rot * p * 2.02;
		a *= 0.5;
	}
	return v;
}

float cycle_hash(float c) {
	return fract(sin(c * 127.1 + 3.7) * 43758.5453);
}

// ---------- P10 GPU 常驻层的整数哈希（与 TerrainKernel.hash2 逐位一致）----------
uint gpu_hash_bits(int ix, int iz, int seed) {
	uint h = uint(ix) * 374761393u + uint(iz) * 668265263u + uint(seed) * 1442695041u;
	h = (h ^ (h >> 13u)) * 1274126177u;
	return h ^ (h >> 16u);
}

float gpu_hash2(int ix, int iz, int seed) {
	return float(gpu_hash_bits(ix, iz, seed)) / 4294967295.0;
}

float gpu_round(float x) {
	return x >= 0.0 ? floor(x + 0.5) : -floor(-x + 0.5);
}

int gpu_world_key(int cell_i, float inner_m, int tile10) {
	int base = cell_i * tile10;
	return cell_i >= 0 ? base + int(floor(inner_m * 10.0 + 0.5))
			: base - int(floor(0.5 - inner_m * 10.0));
}

void vertex() {
	float wt = time_override >= 0.0 ? time_override : time;
	float t = clamp(UV.y, 0.0, 1.0);
	v_h = t;
	float phase_r = INSTANCE_CUSTOM.r;
	float tint_g = INSTANCE_CUSTOM.g;
	vec2 wpos = field_origin + INSTANCE_CUSTOM.ba;
	v_btint = clamp(COLOR.r, 0.0, 1.0);
	v_world = wpos;

	// 风方向（世界 XZ）：零向量兜底，绝不允许归一化 NaN。
	vec2 wd2 = wind_direction.xz;
	if (dot(wd2, wd2) < 0.0001)
		wd2 = vec2(1.0, 0.0);
	wd2 = normalize(wd2);

	vec3 origin = vec3(0.0);
	vec3 up_n = vec3(0.0, 1.0, 0.0);
	vec3 rel = vec3(0.0);
	vec3 nlocal = vec3(0.0, 1.0, 0.0);
	bool gpu_invalid = false;
	bool is_gpu = gpu_mode > 0.5;

	if (is_gpu) {
		int iid = INSTANCE_ID;
		int k = iid % gpu_seats;
		int ci = iid / gpu_seats;
		vec4 rin = textureLod(gpu_ring_tex, vec2((float(ci) + 0.5) / float(gpu_ring_cells), 0.5), 0.0);
		ivec2 rel_c = ivec2(int(floor(rin.r + 0.5)), int(floor(rin.g + 0.5)));
		ivec2 wc = ivec2(int(floor(gpu_cam_cell.x + 0.5)),
				int(floor(gpu_cam_cell.y + 0.5))) + rel_c;
		int n0 = int(floor(rin.b + 0.5));
		int kk = k * gpu_stride;
		if (kk >= n0) {
			gpu_invalid = true;
		} else {
			int pidx = clamp(int(gpu_hash2(wc.x, wc.y, gpu_seed + 601) * 4.0), 0, 3);
			int off = int(gpu_hash2(wc.x, wc.y, gpu_seed + 602) * 1600.0) % 1600;
			float puv_x = (float((kk + off) % 1600) + 0.5) / 1600.0;
			float puv_y = (float(pidx) + 0.5) / 4.0;
			int slot = int(textureLod(gpu_perm_tex, vec2(puv_x, puv_y), 0.0).r + 0.5);
			int gx = slot % 40;
			int gz = slot / 40;
			float cell_m = gpu_tile / 40.0;
			float h1 = gpu_hash2(wc.x * 1600 + kk, wc.y * 1600 - kk, gpu_seed + 501);
			float h2 = gpu_hash2(wc.x * 1600 + kk + 911, wc.y * 1600 - kk - 577, gpu_seed + 502);
			float lx = (float(gx) + 0.15 + h1 * 0.7) * cell_m;
			float lz = (float(gz) + 0.15 + h2 * 0.7) * cell_m;
			float wx = float(wc.x) * gpu_tile + lx;
			float wz = float(wc.y) * gpu_tile + lz;
			int tile10 = int(floor(gpu_tile * 10.0 + 0.5));
			int kx = gpu_world_key(wc.x, wx - float(wc.x) * gpu_tile, tile10);
			int kz = gpu_world_key(wc.y, wz - float(wc.y) * gpu_tile, tile10);

			vec2 g = (vec2(wx, wz) - gpu_grid_origin) * gpu_grid_inv;
			float gn = gpu_grid_n;
			float ix0 = clamp(floor(g.x), 0.0, gn - 2.0);
			float iz0 = clamp(floor(g.y), 0.0, gn - 2.0);
			float ttx = clamp(g.x - ix0, 0.0, 1.0);
			float ttz = clamp(g.y - iz0, 0.0, 1.0);
			vec2 gux = vec2((ix0 + 0.5) / gn, (ix0 + 1.5) / gn);
			vec2 guz = vec2((iz0 + 0.5) / gn, (iz0 + 1.5) / gn);
			vec4 s00 = textureLod(gpu_grid_tex, vec2(gux.x, guz.x), 0.0);
			vec4 s10 = textureLod(gpu_grid_tex, vec2(gux.y, guz.x), 0.0);
			vec4 s01 = textureLod(gpu_grid_tex, vec2(gux.x, guz.y), 0.0);
			vec4 s11 = textureLod(gpu_grid_tex, vec2(gux.y, guz.y), 0.0);
			vec4 gv = mix(mix(s00, s10, ttx), mix(s01, s11, ttx), ttz);
			float wy = gv.r;
			vec3 up0 = normalize(vec3(gv.g, 1.0, gv.b));
			float tilt_x = (gpu_hash2(kx + 17, kz - 31, gpu_seed + 21) - 0.5) * 0.42;
			float tilt_z = (gpu_hash2(kx - 11, kz + 9, gpu_seed + 22) - 0.5) * 0.42;
			vec3 up = normalize(up0 + vec3(tilt_x, 0.0, tilt_z));
			float yaw = gpu_hash2(kx * 7 + kz, kx - kz * 3, gpu_seed + 23) * TAU;
			vec3 right = vec3(1.0, 0.0, 0.0) - up * up.x;
			if (dot(right, right) < 0.0001)
				right = vec3(0.0, 0.0, -1.0) - up * up.z;
			right = normalize(right);
			float cy = cos(yaw);
			float sy = sin(yaw);
			right = right * cy + cross(up, right) * sy + up * dot(up, right) * (1.0 - cy);
			vec3 forward = normalize(cross(up, right));
			float s = (0.8 + gpu_hash2(kx + 101, kz * 3 - 17, gpu_seed + 24) * 0.4) * gv.a;

			origin = vec3(wx, wy, wz);
			rel = right * VERTEX.x + (up * s) * VERTEX.y + forward * VERTEX.z;
			up_n = up;
			// 世界法线：低模档把网格法线与坡面法线混合；草法线向地形法线靠拢保证受光统一。
			vec3 nl = normalize(right * NORMAL.x + up * NORMAL.y + forward * NORMAL.z);
			if (lod_tier >= 1)
				nl = normalize(mix(nl, up, 0.35));
			nlocal = normalize(mix(nl, up, terrain_normal_blend));
			phase_r = gpu_hash2(kx + 5, kz * 13, gpu_seed + 25);
			tint_g = gpu_hash2(kx + 9, kz * 17, gpu_seed + 26);
			wpos = vec2(wx, wz);
		}
	} else {
		origin = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
		rel = VERTEX;
		vec3 nl = NORMAL;
		if (lod_tier >= 1)
			nl = normalize(mix(nl, vec3(0.0, 1.0, 0.0), 0.35));
		nlocal = normalize(mix(nl, vec3(0.0, 1.0, 0.0), terrain_normal_blend));
	}

	v_tint = clamp(tint_g, 0.0, 1.0);

	if (gpu_invalid) {
		VERTEX = vec3(0.0);
		NORMAL = vec3(0.0, 1.0, 0.0);
		v_wind = 0.0;
		v_wpos = vec3(0.0);
		v_world = vec2(0.0);
		v_wn = vec3(0.0, 1.0, 0.0);
	} else {

		// ---- 阵风层（世界 XZ 滚动 FBM，波宽 10~20m）+ 抖动 + 偶发飓风 ----
		vec2 gwind = -wd2;
		vec2 gust_uv = origin.xz / gust_wavelength
			- gwind * (wt * gust_speed / gust_wavelength);
		float gust = fbm(gust_uv + vec2(11.3, 7.1));
		float gust01 = smoothstep(0.22, 0.62, gust);
		float ang = (gust - 0.5) * gust_dir_variance;
		mat2 rot_w = mat2(vec2(cos(ang), -sin(ang)), vec2(sin(ang), cos(ang)));
		vec2 dir2 = normalize(rot_w * wd2);

		float tier_jit = lod_tier == 0 ? 1.0 : (lod_tier == 1 ? 0.28 : 0.0);
		float tier_bend = lod_tier == 0 ? 1.0 : (lod_tier == 1 ? 0.72 : 0.50);
		float phase = phase_r * TAU;
		float jitter = sin(wt * jitter_speed + phase);
		float jitter01 = 0.5 + 0.5 * jitter;
		jitter01 = mix(0.5, jitter01, tier_jit);

		// 弯折角（弧度）：位移系数 × 角度增益；飓风峰值压到接近 90°。
		float bend_m = wind_strength * wind_enabled
			* mix(1.0 - gust_strength, 1.0, gust01)
			* mix(1.0 - jitter_strength, 1.0, jitter01) * tier_bend;

		float cyc = floor(wt / max(hurricane_period, 1.0));
		float local_t = fract(wt / max(hurricane_period, 1.0));
		float fire = step(0.52, cycle_hash(cyc));
		float peak_at = 0.28 + 0.44 * cycle_hash(cyc + 19.0);
		float hw = max(hurricane_peak, 0.01);
		float dt = (local_t - peak_at) / hw;
		float envelope = exp(-dt * dt * 2.2);
		float proj = dot(origin.xz, wd2);
		float front = sin((proj / max(hurricane_wavelength, 1.0)
				- wt * hurricane_speed / max(hurricane_wavelength, 1.0)) * TAU);
		float band = smoothstep(0.05, 0.85, front);
		float hurricane = hurricane_on * wind_enabled * fire * envelope * band
			* hurricane_strength * (0.75 + 0.5 * cycle_hash(cyc + 7.0));
		bend_m += hurricane * tier_bend;

		// 茎秆弯折沿高度按 S 形分布：根部固定、叶尖满幅，绕根部刚性旋转保持叶长不被拉长。
		float it = 1.0 - t;
		float bez = 3.0 * it * it * t * stiffness
			+ 3.0 * it * t * t * 1.0
			+ t * t * t * 1.0;
		float weight = bez * pow(t, 1.20);
		float bend_angle = clamp(bend_m * 0.95, 0.0, 1.50);
		float angle_v = bend_angle * weight;
		v_wind = bend_angle;

		vec3 final_world;
		if (is_gpu) {
			vec3 rel_bent = toon_bend_rotate(rel, up_n, dir2, angle_v);
			vec3 n_bent = toon_bend_rotate(nlocal, up_n, dir2, angle_v * 0.65);
			VERTEX = origin + rel_bent;
			NORMAL = normalize(n_bent);
			v_wpos = VERTEX;
			v_wn = normalize(NORMAL);
		} else {
			vec3 wd_loc3 = transpose(mat3(MODEL_MATRIX)) * vec3(dir2.x, 0.0, dir2.y);
			vec2 wd_loc = wd_loc3.xz;
			if (dot(wd_loc, wd_loc) < 1e-6)
				wd_loc = vec2(1.0, 0.0);
			wd_loc = normalize(wd_loc);
			vec3 v_bent = toon_bend_rotate(VERTEX, vec3(0.0, 1.0, 0.0), wd_loc, angle_v);
			vec3 n_bent = toon_bend_rotate(nlocal, vec3(0.0, 1.0, 0.0), wd_loc, angle_v * 0.65);
			VERTEX = v_bent;
			NORMAL = normalize(n_bent);
			final_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
			v_wpos = final_world;
			v_wn = normalize(mat3(MODEL_MATRIX) * NORMAL);
		}
	}
	}

void fragment() {
	float wt = time_override >= 0.0 ? time_override : time;
	// 与地形草层（L3）共用同一世界色场，保证 L2→L3 过渡颜色连续。
	vec3 base = toon_grass_col(v_world, root_color, tip_color, dry_color,
			map_seed, wt, wind_dir, 0.5);
	// 叶片从根到尖的自然明暗（根部略暗、尖端略亮，平均≈地表草色），不再出现旧版反向 AO。
	float hgrad = smoothstep(0.0, 0.92, v_h);
	vec3 col = base * mix(0.91, 1.18, hgrad);
	// 逐株色调（均值 1.0）+ 低模档顶点色扰动（均值 1.0），不改变整体色相。
	col *= mix(0.93, 1.07, v_tint);
	if (lod_tier >= 1)
		col *= mix(0.90, 1.10, v_btint);
	// 根部接触 AO。
	float root_ao = mix(1.0 - ao_strength * 0.55, 1.0, smoothstep(0.0, 0.32, v_h));
	col *= root_ao;
	// 与地形一致的刻面色阶（极轻微，让草叶受光方向与坡面/地表同源）。
	vec3 key = toon_key_dir(normalize(sun_dir));
	float ndl = clamp(dot(normalize(v_wn), key) * 0.5 + 0.5, 0.0, 1.0);
	float b1 = smoothstep(0.58, 0.62, ndl);
	float b2 = smoothstep(0.78, 0.82, ndl);
	col *= 0.95 + 0.08 * b1 + 0.02 * b2;
	// 风越大草叶略压暗（体积感），幅度温和，与地面草色保持同亮度级。
	col *= 1.0 - 0.10 * smoothstep(0.35, 1.35, v_wind);

	vec3 col_shade = toon_shade_of(col, grass_shadow_pal);
	float dist = distance(v_wpos, cam_pos);
	float fog_k = smoothstep(fog_near, fog_far, dist);

	if (lod_tier == 2) {
		float d2 = distance(v_world, cam_pos.xz);
		float fade2 = 1.0 - smoothstep(far_dist - 26.0, far_dist, d2);
		if (toon_bayer4(FRAGCOORD.xy) > fade2) {
			discard;
		}
	}

	vec3 packed_albedo;
	vec3 packed_emission;
	toon_pack_colors(col, col_shade, fog_color, fog_k, packed_albedo, packed_emission);
	ALBEDO = packed_albedo;
	EMISSION = packed_emission;
	METALLIC = 0.0;
	ROUGHNESS = 1.0;
	SPECULAR = 0.0;
	ALPHA = 1.0;
}

void light() {
	float vis = clamp(ATTENUATION, 0.0, 1.0)
			* toon_cloud_shadow(v_wpos, sun_dir, time);
	DIFFUSE_LIGHT += LIGHT_COLOR * vis * TOON_LIGHT_GAIN;
}
