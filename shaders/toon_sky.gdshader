shader_type sky;

// ---------------------------------------------------------------------------
// 赛璐璐天空（移植自 tennis/sky_look.gdshader）。
//
// 不是"按时间段准备四张天空图"，而是一条由太阳仰角驱动的公式：
//   垂直渐变（地平线 → 天顶，可量化色阶）
//   + 贴地雾带（橙带的成因，随仰角自动出现/消失）
//   + 太阳硬边本体 + 连续光晕
//   + 夜间月亮 + 星空
//
// 所有颜色 uniform 由 SkyLookModel.sample(elevation) 在一帧内统一灌入，
// 天最橙的仰角与云最暖的仰角因此是同一条 ramp 上的同一个点。
// 色阶 bands 只作用在垂直方向，水平保持连续，否则地平线会碎成台阶。
// ---------------------------------------------------------------------------

uniform vec3 sky_top : source_color = vec3(0.34, 0.58, 0.82);   // 天顶
uniform vec3 sky_mid : source_color = vec3(0.70, 0.84, 0.92);   // 中天（色阶中间锚）
uniform vec3 sky_low : source_color = vec3(0.94, 0.91, 0.82);   // 地平线
uniform vec3 ground_color : source_color = vec3(0.06, 0.10, 0.18);
uniform vec3 haze_color : source_color = vec3(0.95, 0.71, 0.52);
uniform vec3 sun_color_v : source_color = vec3(1.0, 0.95, 0.85);
uniform vec3 sun_dir = vec3(-0.84, 0.32, -0.44);  // 指向视觉太阳（不是光线方向）
uniform vec3 moon_dir = vec3(0.0, 0.44, -0.90);
uniform vec3 moon_color : source_color = vec3(0.75, 0.84, 1.0);
uniform float moon : hint_range(0.0, 1.0) = 0.0;

uniform float horizon_curve : hint_range(0.12, 1.2) = 0.42;
uniform float bands : hint_range(0.0, 16.0) = 6.0;
uniform float band_soft : hint_range(0.01, 0.5) = 0.07;

uniform float sun_disc_cos : hint_range(0.98, 1.0) = 0.99985;
uniform float sun_disc_soft : hint_range(0.00001, 0.02) = 0.0004;
uniform float sun_power : hint_range(1.0, 12.0) = 2.6;
uniform float halo : hint_range(0.0, 4.0) = 0.9;
uniform float halo_width : hint_range(0.02, 1.4) = 0.42;

uniform float haze : hint_range(0.0, 1.5) = 0.55;
uniform float haze_height : hint_range(0.02, 0.8) = 0.16;

uniform float stars : hint_range(0.0, 1.0) = 0.0;
uniform float star_rot = 0.0;
uniform float sky_time = 0.0;

// ---------------------------------------------------------------------------
// 体积云（移植自 tennis/vol_clouds.gdshader 的赛璐璐体积云）。
//
// 不用几何云片：视线与「云层水平 slab」求交后做密度积分，于是
//   · 云是连续的体积，会随视点抬高自然露出顶部、钻进云里自然变暗；
//   · 云属于天空本身，永远不会和地形/水面争深度（不需要球壳也不穿帮）；
//   · 没有向光 march —— 体积感来自透视累积，受光用高度三档色 + 硬边轮廓补。
// 尺度按公里级地形放大：云底 1.5km、云顶 4.2km、最远 42km，一朵云横跨 1~2km。
// ---------------------------------------------------------------------------
uniform float cloud_on : hint_range(0.0, 1.0) = 1.0;
uniform float cloud_steps : hint_range(0.0, 32.0) = 16.0;
uniform float cloud_base = 1600.0;        // 云底海拔（米）
uniform float cloud_top = 3000.0;         // 云顶海拔（米）
uniform float cloud_cluster : hint_range(0.0, 1.0) = 0.40;  // 云团聚簇门限
uniform float cloud_cluster_scale = 0.00070;                // 聚簇尺度倒数（≈1.4km）
uniform float cloud_max_dist = 9000.0;    // 最远采样距离（米）
uniform float cloud_coverage : hint_range(0.0, 1.0) = 0.45;
uniform float cloud_density : hint_range(0.0002, 0.02) = 0.0040;
uniform float cloud_scale = 0.0014;       // 一朵云的水平尺度倒数（≈700m）
uniform vec3 cloud_light : source_color = vec3(0.98, 0.96, 0.90);
uniform vec3 cloud_shadow : source_color = vec3(0.55, 0.60, 0.72);
uniform vec3 cloud_haze : source_color = vec3(0.90, 0.88, 0.88);
uniform vec3 cloud_rim : source_color = vec3(1.0, 0.96, 0.88);
uniform float cloud_rim_energy : hint_range(0.0, 1.0) = 0.5;
uniform vec3 rim_dir = vec3(-0.84, 0.32, -0.44);
uniform vec3 cam_pos = vec3(0.0, 2.0, 0.0);   // 由 Main 每帧灌入（天空无相机矩阵）
uniform vec2 wind_dir = vec2(1.0, 0.0);
uniform float wind_speed = 1.0;
uniform float cloud_speed = 0.025;
uniform float time = 0.0;

// 在显示空间（sRGB）插值，而不是线性空间：
// 线性插值在"亮暖色 + 暗冷色"之间会把色相吃掉（黄昏天顶被洗成粉灰）。
vec3 to_srgb(vec3 c) { return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2)); }
vec3 to_lin(vec3 c) { return pow(max(c, vec3(0.0)), vec3(2.2)); }
vec3 mix_srgb(vec3 a, vec3 b, float t) {
	return to_lin(mix(to_srgb(a), to_srgb(b), clamp(t, 0.0, 1.0)));
}

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

// 把 0..1 切成 n 层，层间留 s 宽的软过渡带（不能为 0，否则远处硬边锯齿）。
float cel(float v, float n, float s) {
	float b = v * n;
	float f = floor(b);
	return (f + smoothstep(0.5 - s, 0.5 + s, fract(b))) / n;
}

// ---------------------------------------------------------------------------
// 体积云
// ---------------------------------------------------------------------------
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

// 两层噪声 + 高度塑形就够。这里不能上 fbm 的软雾：软过渡会让每根视线都积出
// 半透明灰纱，边缘没有「云」的轮廓，只剩一团雾。
float cloud_density_at(vec3 p) {
	float span = max(cloud_top - cloud_base, 1.0);
	float h = clamp((p.y - cloud_base) / span, 0.0, 1.0);
	// 云底平、云顶一团一团。顶边必须在 slab 上界**之前**淡到 0，
	// 否则从上方看会看到云被水平切掉的一刀平边。
	float shape = smoothstep(0.0, 0.10, h) * (1.0 - smoothstep(0.62, 0.97, h));
	vec2 drift = wind_dir * (time * (6.0 + wind_speed * 4.0));
	vec3 q = vec3((p.x + drift.x) * cloud_scale,
			p.y * cloud_scale * 0.95,
			(p.z + drift.y) * cloud_scale);
	float n = noise3(q) * 0.66 + noise3(q * 2.7 + vec3(11.0, 3.0, 7.0)) * 0.34;
	// 阈值必须明显高于噪声均值（0.5），云隙才是真空隙而不是半透明灰纱。
	// 0.70~0.40 的直达映射让 coverage 0~1 对应「无云 → 阴天」的整段手感，
	// 用 sqrt 压缩会把它全挤到均值附近，于是怎么调都是一块灰顶。
	float cov = clamp(cloud_coverage, 0.0, 1.0);
	float th = mix(0.70, 0.40, cov);
	float dens = smoothstep(th - 0.020, th + 0.020, n);
	// 聚簇：一层 8km 级的低频遮罩决定「今天这片天空哪里有云团」。
	// 没有它，无限延伸的云板用任何覆盖率都会读成一整块阴天天花板。
	vec2 cd = drift * 0.6;
	float cl = noise3(vec3((p.x + cd.x) * cloud_cluster_scale, 3.7,
			(p.z + cd.y) * cloud_cluster_scale));
	dens *= smoothstep(cloud_cluster - 0.10, cloud_cluster + 0.10, cl);
	return dens * shape;
}

// 返回不透明度，颜色写进 col。
float cloud_march(vec3 d, out vec3 col) {
	col = vec3(0.0);
	if (cloud_on < 0.5 || cloud_steps < 1.0)
		return 0.0;
	if (abs(d.y) < 0.0015)
		return 0.0;
	// 视线与水平云层求交：相机在云下 / 云中 / 云上三种情况都成立。
	float t0 = (cloud_base - cam_pos.y) / d.y;
	float t1 = (cloud_top - cam_pos.y) / d.y;
	float t_near = max(min(t0, t1), 0.0);
	float t_far = min(max(t0, t1), cloud_max_dist);
	if (t_far <= t_near + 1.0)
		return 0.0;
	// 掠射角：云层在几何上趋于无穷远，靠淡出收边。硬切会在地平线上拉出
	// 一条比天空还亮的带 —— 那正是「满屏横条」的病根。
	float horizon = smoothstep(0.085, 0.215, abs(d.y));
	if (horizon < 0.002)
		return 0.0;

	float span = max(cloud_top - cloud_base, 1.0);
	float steps = max(cloud_steps, 1.0);
	float dt = (t_far - t_near) / steps;
	// 抖动起点：否则每层采样都落在同一高度，云的边缘会浮出台阶状横纹。
	float jit = hash31(vec3(d * 512.0));
	float trans = 1.0;
	float acc = 0.0;
	float acc_h = 0.0;
	for (int i = 0; i < 32; i++) {
		if (float(i) >= steps || trans < 0.04)
			break;
		vec3 p = cam_pos + d * (t_near + (float(i) + jit) * dt);
		float dens = cloud_density_at(p);
		if (dens <= 0.002)
			continue;
		float hh = clamp((p.y - cloud_base) / span, 0.0, 1.0);
		float a = 1.0 - exp(-dens * dt * cloud_density);
		acc_h += trans * a * hh;
		acc += trans * a;
		trans *= (1.0 - a);
	}
	float alpha = (1.0 - trans) * horizon;
	// 硬阶跃：0.22 以下的薄纱直接不要（否则整片天蒙一层灰），
	// 0.22~0.32 是一条很窄的过渡带 —— 轮廓就落在它上面。
	alpha *= smoothstep(0.32, 0.42, alpha);
	if (alpha < 0.02)
		return 0.0;

	float h_avg = acc_h / max(acc, 0.001);
	// 高度三档色。整块云只取一档，色阶边界才是一条干净的线；再叠一点低频
	// 抖动 —— 否则同一片云堤上每朵云都同色，读成一块灰盖。
	float tone = noise3(vec3(d.xz * 2.4, d.y * 1.6) + vec3(31.0, 17.0, 7.0)) - 0.5;
	float tier = floor(clamp(h_avg + tone * 0.18 + 0.10, 0.0, 0.999) * 3.0) / 2.0;
	vec3 c = mix_srgb(cloud_shadow, cloud_light, tier);
	// 便宜的自阴影：不透明度越高 = 视线穿得越深 = 越暗。这一条把「一团体积」
	// 和「一张纸」分开 —— 只靠高度三档，同一层云堤会是一整片同色。
	float depth_k = smoothstep(0.30, 0.92, 1.0 - trans);
	c = mix_srgb(c, cloud_shadow, depth_k * 0.30);
	// 云顶朝光的一侧先亮一档，替代向上的光 march，成本为 0。
	float facing = clamp(dot(d, normalize(rim_dir)), 0.0, 1.0);
	float top_lit = smoothstep(0.45, 0.95, h_avg) * facing;
	c = mix_srgb(c, min(cloud_rim * 1.30, vec3(1.0)), top_lit * cloud_rim_energy * 0.50);
	// 远云并进地平线雾色（自己做空气透视，不吃环境雾）。
	float dist = (t_near + t_far) * 0.5;
	c = mix_srgb(c, cloud_haze, clamp((dist - 9000.0) / 18000.0, 0.0, 1.0) * 0.55);
	// 硬边轮廓：只取接近实心的那一圈（0.70~0.90），半透明薄纱不参与 ——
	// 否则每穿过一层薄云就多一圈同心亮环，云会变成等高线图。
	float rim_band = step(0.70, alpha) * (1.0 - step(0.90, alpha));
	float rim_w = rim_band * (0.30 + 0.70 * facing) * (0.4 + cloud_rim_energy);
	c = mix_srgb(c, min(cloud_rim * 1.45, vec3(1.0)), clamp(rim_w * 0.34, 0.0, 1.0));
	col = c;
	return alpha;
}

void sky() {
	vec3 d = normalize(EYEDIR);
	float y = d.y;

	// ---------- 上半球：地平线 → 天顶 ----------
	float up = clamp(y, 0.0, 1.0);
	float k = pow(up, horizon_curve);
	if (bands > 0.5) {
		k = cel(k, bands, band_soft);
	}
	// 三段渐变：low → mid（中天）→ top（天顶），保证三档锚点色都用到。
	vec3 col = mix_srgb(sky_low, sky_mid, clamp(k * 2.0, 0.0, 1.0));
	col = mix_srgb(col, sky_top, clamp(k * 2.0 - 1.0, 0.0, 1.0));

	// 贴地雾带：横向整条，随仰角出现/消失（橙带成因）。
	float band = 1.0 - smoothstep(0.0, haze_height, up);
	col = mix_srgb(col, haze_color, band * haze);

	// 下半球：地平线 → 地面暗色。
	if (y < 0.0) {
		float g = smoothstep(0.0, 0.35, -y);
		col = mix_srgb(sky_low, ground_color, g);
	}

	// ---------- 太阳：硬边本体 + 连续光晕 ----------
	vec3 sd = normalize(sun_dir);
	float c = dot(d, sd);
	float above = smoothstep(-0.10, 0.03, sd.y);
	float cos_w = cos(clamp(halo_width, 0.02, 1.4));
	float g = clamp((c - cos_w) / max(1.0 - cos_w, 0.0001), 0.0, 1.0);
	// 光晕是发光能量，必须连续衰减；量化会读成一圈贴纸描边。
	float glow = pow(g, 2.2) * halo * above;
	col += sun_color_v * glow * 0.9;
	float disc = smoothstep(sun_disc_cos - sun_disc_soft, sun_disc_cos + sun_disc_soft, c);
	col = mix_srgb(col, sun_color_v * sun_power, disc * above);

	// ---------- 月亮：硬边月盘 + 连续月晕 ----------
	if (moon > 0.001) {
		vec3 md = normalize(moon_dir);
		float mc = dot(d, md);
		float mg = clamp((mc - cos(0.12)) / max(1.0 - cos(0.12), 0.0001), 0.0, 1.0);
		col += moon_color * pow(mg, 2.6) * moon * 0.10;
		float mdisc = smoothstep(cos(0.026) - 0.0008, cos(0.026) + 0.0008, mc);
		col = mix_srgb(col, moon_color * 1.5, mdisc * moon);
	}

	// ---------- 星空：只在夜里、只在上半球 ----------
	if (stars > 0.001 && y > 0.0) {
		float cr = cos(star_rot);
		float sr = sin(star_rot);
		vec2 sky_xz = vec2(d.x * cr - d.z * sr, d.x * sr + d.z * cr);
		vec2 g2 = sky_xz / max(0.20, y + 0.30);
		float n = hash21(floor(g2 * 220.0));
		float tw = 0.75 + 0.25 * sin(sky_time * 2.0 + n * 30.0);
		float s = step(0.9972, n) * tw;
		col += vec3(0.82, 0.88, 1.0) * s * stars * smoothstep(0.0, 0.30, y);
	}

	// ---------- 体积云：最后合成，于是云自然挡住太阳/月亮/星空 ----------
	vec3 cloud_c;
	float cloud_a = cloud_march(d, cloud_c);
	if (cloud_a > 0.0)
		col = mix_srgb(col, cloud_c, cloud_a);

	COLOR = col;
}
