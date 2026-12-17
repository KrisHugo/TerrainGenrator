// 统一风格化光照 / 云影 / 雾 / 草色公共函数。
// 所有空间着色器（地形 CPU/GPU、水面、草海、树石、草场）以及天空共用本文件，
// 确保：色彩空间（sRGB 调色 -> 线性输出）、远距雾、太阳/月亮真阴影、云影、
// 地表草层与草叶底色使用同一套公式与同一组 uniform。
//
// 公共 uniform（由 ToonStyle.apply_params + Main/TerrainWorld 时间同步写入）：
uniform float cloud_base = 1600.0;
uniform float cloud_top = 3000.0;
uniform float cloud_cluster = 0.40;
uniform float cloud_cluster_scale = 0.00070;
uniform float cloud_scale = 0.0014;
uniform float cloud_coverage = 0.45;
uniform float cloud_shadow_strength = 0.66;
// 统一直射光增益：替代旧 1/PI，让太阳/月亮与阴影在风格化色板上真正可读（所有受光材质同一条）。
const float TOON_LIGHT_GAIN = 0.78;
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform float wind_speed = 1.0;
uniform float time = 0.0;

// ------------------------------ 哈希 / 噪声 ------------------------------
float toon_hash21(vec2 p) {
	uvec2 q = uvec2(ivec2(p)) * uvec2(374761393u, 668265263u);
	uint h = q.x ^ q.y;
	h = (h ^ (h >> 13u)) * 1274126177u;
	h ^= h >> 16u;
	return float(h & 0x00FFFFFFu) / 16777216.0;
}

float toon_vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	float a = toon_hash21(i);
	float b = toon_hash21(i + vec2(1.0, 0.0));
	float c = toon_hash21(i + vec2(0.0, 1.0));
	float d = toon_hash21(i + vec2(1.0, 1.0));
	return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

float toon_khash2(int ix, int iz, int sd) {
	uint h = uint(ix) * 374761393u + uint(iz) * 668265263u + uint(sd) * 1442695041u;
	h = (h ^ (h >> 13u)) * 1274126177u;
	return float(h ^ (h >> 16u)) / 4294967295.0;
}

float toon_kvnoise(vec2 p, int sd) {
	vec2 fl = floor(p);
	ivec2 i = ivec2(fl);
	vec2 f = p - fl;
	float u = f.x * f.x * f.x * (f.x * (f.x * 6.0 - 15.0) + 10.0);
	float v = f.y * f.y * f.y * (f.y * (f.y * 6.0 - 15.0) + 10.0);
	float a = toon_khash2(i.x, i.y, sd);
	float b = toon_khash2(i.x + 1, i.y, sd);
	float c = toon_khash2(i.x, i.y + 1, sd);
	float d = toon_khash2(i.x + 1, i.y + 1, sd);
	return (a + (b - a) * u) * (1.0 - v) + (c + (d - c) * u) * v;
}

float toon_bayer4(vec2 c) {
	const float m[16] = float[16](
		 0.0,  8.0,  2.0, 10.0,
		12.0,  4.0, 14.0,  6.0,
		 3.0, 11.0,  1.0,  9.0,
		15.0,  7.0, 13.0,  5.0);
	ivec2 p = ivec2(mod(floor(c), 4.0));
	return m[p.y * 4 + p.x] / 16.0;
}

float toon_hash31(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

float toon_noise3(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	vec3 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(mix(toon_hash31(i), toon_hash31(i + vec3(1.0, 0.0, 0.0)), u.x),
			mix(toon_hash31(i + vec3(0.0, 1.0, 0.0)), toon_hash31(i + vec3(1.0, 1.0, 0.0)), u.x), u.y),
		mix(mix(toon_hash31(i + vec3(0.0, 0.0, 1.0)), toon_hash31(i + vec3(1.0, 0.0, 1.0)), u.x),
			mix(toon_hash31(i + vec3(0.0, 1.0, 1.0)), toon_hash31(i + vec3(1.0, 1.0, 1.0)), u.x), u.y),
		u.z);
}

// ------------------------------ 体积云密度（天空与云影同源）------------------------------
float toon_cloud_density_at(vec3 p, float tm) {
	float span = max(cloud_top - cloud_base, 1.0);
	float h = clamp((p.y - cloud_base) / span, 0.0, 1.0);
	float shape = smoothstep(0.0, 0.10, h) * (1.0 - smoothstep(0.62, 0.97, h));
	// 云漂移统一速度：约 56 m/s（wind_speed=1），云影会在数秒内扫过地表，
	// 同时天空体积云与地面云影使用同一 time，位置严格同步。
	vec2 drift = wind_dir * (tm * (32.0 + wind_speed * 24.0));
	vec3 q = vec3((p.x + drift.x) * cloud_scale,
			p.y * cloud_scale * 0.95,
			(p.z + drift.y) * cloud_scale);
	float n = toon_noise3(q) * 0.66 + toon_noise3(q * 2.7 + vec3(11.0, 3.0, 7.0)) * 0.34;
	float cov = clamp(cloud_coverage, 0.0, 1.0);
	float th = mix(0.70, 0.40, cov);
	float dens = smoothstep(th - 0.020, th + 0.020, n);
	vec2 cd = drift * 0.6;
	float cl = toon_noise3(vec3((p.x + cd.x) * cloud_cluster_scale, 3.7,
			(p.z + cd.y) * cloud_cluster_scale));
	dens *= smoothstep(cloud_cluster - 0.10, cloud_cluster + 0.10, cl);
	return dens * shape;
}

// 地面/海面/草/树石统一的云影可见度：0=云影内，1=无云影。
// 沿真实光向（太阳/月亮）投影到云层中段采样同一体积云密度，因而云影方向和天空云团
// 一致，并随云漂移、随光向（黄昏长影、夜晚月光）自然变化。
float toon_cloud_shadow(vec3 wpos, vec3 light_dir, float tm) {
	vec3 ld = normalize(light_dir);
	if (ld.y < 0.045)
		return 1.0;
	if (wpos.y >= cloud_base)
		return 1.0;
	float mid_y = mix(cloud_base, cloud_top, 0.55);
	float t = (mid_y - wpos.y) / max(ld.y, 0.045);
	if (t <= 0.0 || t > 26000.0)
		return 1.0;
	vec3 p = wpos + ld * t;
	float dens = toon_cloud_density_at(p, tm);
	float k = smoothstep(0.22, 0.56, dens);
	float grazing = smoothstep(0.04, 0.20, ld.y);
	return clamp(1.0 - k * cloud_shadow_strength * grazing, 0.0, 1.0);
}

// ------------------------------ 色彩空间 / 统一两色打包 ------------------------------
vec3 toon_to_linear(vec3 c) {
	return pow(max(c, vec3(0.0)), vec3(2.2));
}

// 亮部 / 暗部 / 雾色都按 sRGB（调色板显示空间）混好后再转线性。
// ALBEDO 承载亮部增量、EMISSION 承载暗部底色；light() 统一输出 LIGHT_COLOR * vis / PI。
// 所有受光材质（地形/水/草/树石）共用这一条路径，阴影 = 换到调色板暗部配方，不是简单乘黑。
void toon_pack_colors(vec3 lit_srgb, vec3 shade_srgb, vec3 fog_srgb, float fog_k,
		out vec3 albedo, out vec3 emission) {
	vec3 l = toon_to_linear(mix(lit_srgb, fog_srgb, clamp(fog_k, 0.0, 1.0)));
	vec3 s = toon_to_linear(mix(shade_srgb, fog_srgb, clamp(fog_k, 0.0, 1.0)));
	s = min(s, l);
	albedo = max(l - s, vec3(0.0));
	emission = s;
}

// 地形/树石/草/水共用的「刻面色阶」key：方位跟随真实太阳/月亮，仰角固定 20°。
vec3 toon_key_dir(vec3 sun) {
	vec2 skxz = sun.xz;
	float skl = length(skxz);
	skxz = skl > 1e-5 ? skxz / skl : vec2(-0.886, -0.464);
	return normalize(vec3(skxz.x, 0.36, skxz.y));
}

// 与地形草层（L3）完全同源的草地底色（sRGB 显示色）：草叶 shader 也调用本函数，
// 让 100m 外草海几何淡出、交给地表草层时颜色连续，不再“一看就露馅”。
vec3 toon_grass_col(vec2 xz, vec3 root_c, vec3 tip_c, vec3 dry_c,
		int map_sd, float tm, vec2 wdir, float dither) {
	vec3 g_base = mix(mix(root_c, tip_c, 0.60), dry_c, 0.07) * 0.94;
	float gt1 = toon_kvnoise(xz / 48.0 + vec2(2.1, 7.3), map_sd + 1401);
	float gt2 = toon_kvnoise(xz / 15.0 + vec2(8.7, 1.9), map_sd + 1403);
	float gtone = mix(0.94, 1.12, clamp(gt1 * 0.6 + gt2 * 0.4, 0.0, 1.0));
	vec2 gwd = wdir;
	float wl = length(gwd);
	gwd = wl > 1e-4 ? gwd / wl : vec2(1.0, 0.0);
	float gw = toon_kvnoise(xz * 0.028 - gwd * (tm * 0.038), map_sd + 1402);
	gtone *= 0.95 + 0.10 * gw;
	vec3 gcol = g_base * gtone;
	float gs1 = toon_vnoise(xz * 0.40 + vec2(5.3, 2.1));
	float gs2 = toon_vnoise(xz * 0.92 + vec2(1.7, 9.4));
	float gsp = gs1 * 0.56 + gs2 * 0.44 + (dither - 0.5) * 0.07;
	float g_dark_sp = 1.0 - smoothstep(0.26, 0.36, gsp);
	float g_lit_sp = smoothstep(0.63, 0.73, gsp);
	gcol = mix(gcol, root_c * 0.72, g_dark_sp * 0.36);
	gcol = mix(gcol, mix(tip_c, dry_c, 0.18), g_lit_sp * 0.36);
	float gdry = smoothstep(0.62, 0.76, toon_vnoise(xz * 0.048 + vec2(4.1, 8.3))) * 0.22;
	gcol = mix(gcol, dry_c, gdry * 0.50);
	return gcol;
}

// 与地形真阴影 / S1 草影完全相同的暗部配方（sRGB 空间）。
vec3 toon_shade_of(vec3 lit_srgb, vec3 pal_shadow_srgb) {
	return mix(lit_srgb * 0.64, pal_shadow_srgb * 0.50, 0.24);
}

// 绕根部把草叶从竖直方向压倒到风向，保持叶长不变（Rodrigues 旋转）。
// rel 是相对根部、到顶点基座的向量（长度=叶长）；up 是草的法线/坡面法线；angle 为本顶点弯折角。
vec3 toon_bend_rotate(vec3 rel, vec3 up, vec2 wd, float angle) {
	vec3 wd3 = vec3(wd.x, 0.0, wd.y);
	vec3 axis = cross(up, wd3);
	float al = length(axis);
	if (al < 1e-5 || abs(angle) < 1e-5)
		return rel;
	axis /= al;
	float c = cos(angle);
	float s = sin(angle);
	return rel * c + cross(axis, rel) * s + axis * dot(axis, rel) * (1.0 - c);
}
