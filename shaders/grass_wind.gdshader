shader_type spatial;
// 任务 3 + 任务 4：整片草浪 + 风格化光照。
// 参考已读：L2 Spatial Shader / L3 my-grass / L4 Stylized Multimesh Grass / L6 Fresnel。
render_mode cull_disabled, depth_prepass_alpha;

// ---- 逐株数据（由 GrassScatter 写入 MultiMesh.INSTANCE_CUSTOM）----
// r = 逐株相位种子（烘焙时由世界格 hash），g = 色调变体，b/a = 世界 XZ 相对 field_origin。
// 注意：相位用世界坐标 hash，不用 INSTANCE_ID —— 避免天气/风向改变时相位跟着实例顺序跳。

// ---- 任务 3：风 ----
uniform vec3 wind_direction = vec3(0.82, -0.15, 0.55); // 严禁零向量（避坑 1）
uniform float wind_strength = 0.44;      // 尖端最大水平位移（米）；1.2m 草 ⇒ 36% 摆幅
uniform float gust_wavelength = 15.0;    // 阵风波宽 10~20m
uniform float gust_speed = 1.6;          // 波前推进速度（世界单位/秒）
uniform float gust_strength = 0.78;      // 阵风层占比
uniform float gust_dir_variance = 0.55;  // 阵风带来的方向扰动（弧度）
uniform float jitter_speed = 15.0;       // 抖动层频率 sin(TIME*15 + phase)
uniform float jitter_strength = 0.30;    // 抖动层占比
uniform float stiffness = 0.16;          // 贝塞尔 p1：根部刚度
uniform float wind_enabled = 1.0;        // 验收用：0=关风，草必须完全静止不抽搐
// P9：矩阵回归用固定时间覆盖（>=0 生效）；正常游玩保持 -1 走内建 TIME。
uniform float time_override = -1.0;

// ---- P9 偶发飓风：低频包络（数分钟一次）+ 空间行进波前 ----
// 大部分时间 hurricane≈0（只看普通风场）；峰值时整片草被压到接近地面。
uniform float hurricane_on = 1.0;        // 0=关闭飓风（对照/回归用）
uniform float hurricane_period = 54.0;   // 周期（秒）
uniform float hurricane_peak = 0.10;     // 峰值窗口占周期比例
uniform float hurricane_strength = 2.6;  // 额外弯折量（米）
uniform float hurricane_wavelength = 42.0; // 波前宽度（米）
uniform float hurricane_speed = 26.0;    // 波前推进速度（米/秒）

// 周期哈希：只用整数周期号，保证同一周期内全场一致（不是逐株随机）。
float cycle_hash(float c) {
	return fract(sin(c * 127.1 + 3.7) * 43758.5453);
}

// ---- 任务 4：配色 / 光照 ----
uniform vec3 root_color : source_color = vec3(0.16, 0.30, 0.11);
uniform vec3 tip_color : source_color = vec3(0.62, 0.78, 0.26);
uniform vec3 dry_color : source_color = vec3(0.72, 0.63, 0.30);
uniform float dry_amount = 0.35;
uniform float noise_scale = 0.09;        // 世界噪声频率（与地表共用同一 fbm）
uniform float ao_strength : hint_range(0.0, 1.0) = 0.55;
uniform float sss_strength = 0.45;       // 假透光（上半段）
uniform float fresnel_strength = 0.28;   // 边缘光（上半段，去塑料感）
uniform float fresnel_power = 4.0;
uniform vec3 rim_color : source_color = vec3(1.0, 0.86, 0.52);
uniform vec3 sun_dir = vec3(-0.6, 0.5, -0.62);
uniform float terrain_normal_blend = 0.75; // 草法线向地形法线（实例 Y 轴）混合
// P0-1 全链路大气透视：颜色带 :source_color，已在线性空间；雾色同空间混，
// 严禁再 pow(2.2)（P8 夜间泛白教训）。雾距由 ToonStyle.apply_fog 统一注入。
uniform vec3 fog_color : source_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform float far_dist = 78.0;      // P0-2：tier3 渐隐起点（GrassScatter.lod_far）
uniform float field_radius = 104.0; // P0-2：草海外缘（GrassScatter.radius）
// P9：tier3 远景贴片的切线空间法线贴图（由 GrassScatter 程序生成，无外部资源）
uniform sampler2D patch_normal_tex : hint_default_white, repeat_enable;
uniform float patch_normal_strength = 0.55;

// ---- 任务 2 保留：LOD 贴片裁切 ----
uniform int lod_tier = 0;
uniform float near_dist = 15.0;
uniform float mid_dist = 40.0;
uniform vec2 field_origin = vec2(0.0);
uniform vec3 cam_pos = vec3(0.0);

varying float v_h;        // UV.y 高度权重（根 0 → 尖 1）
varying float v_tint;     // 逐株色调
varying vec2 v_world;     // 世界 XZ
varying float v_wind;     // 本株风强，供 wind shadow 使用

// 注：TAU 是 Godot spatial shader 内建常量，无需自定义。

// ---------- 值噪声 / FBM（世界坐标滚动采样）----------
float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float noise2(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	float a = hash21(i);
	float b = hash21(i + vec2(1.0, 0.0));
	float c = hash21(i + vec2(0.0, 1.0));
	float d = hash21(i + vec2(1.0, 1.0));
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

// P0-2：4x4 有序抖动 —— 屏幕空间固定，不会随相机移动闪烁（TAA 友好）。
float bayer4(vec2 c) {
	const float m[16] = float[16](
		 0.0,  8.0,  2.0, 10.0,
		12.0,  4.0, 14.0,  6.0,
		 3.0, 11.0,  1.0,  9.0,
		15.0,  7.0, 13.0,  5.0);
	ivec2 p = ivec2(mod(floor(c), 4.0));
	return m[p.y * 4 + p.x] / 16.0;
}

void vertex() {
	float wt = time_override >= 0.0 ? time_override : TIME;  // 矩阵回归可冻结
	float t = clamp(UV.y, 0.0, 1.0);
	v_h = t;
	v_tint = clamp(INSTANCE_CUSTOM.g, 0.0, 1.0);
	v_world = field_origin + INSTANCE_CUSTOM.ba;

	// 实例原点（世界坐标）—— 整株共用一阵风，叶片不会被撕开。
	vec3 origin = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;

	// ---- 阵风层：世界 XZ 滚动 FBM，波宽 10~20m ----
	// 避坑 1：wind_direction 零向量 ⇒ 归一化 NaN ⇒ 整片草消失。此处强制兜底。
	vec2 wd = wind_direction.xz;
	if (dot(wd, wd) < 0.0001) {
		wd = vec2(1.0, 0.0);
	}
	wd = normalize(wd);
	vec2 gwind = -wd;                                   // 波前从一侧推向另一侧
	vec2 gust_uv = origin.xz / gust_wavelength
		- gwind * (wt * gust_speed / gust_wavelength)
		+ INSTANCE_CUSTOM.r * 0.0;                       // 相位不参与阵风（保持连片）
	float gust = fbm(gust_uv + vec2(11.3, 7.1));
	float gust01 = smoothstep(0.22, 0.62, gust);         // 风带（可辨的推进波前）

	// 阵风微调风向，让草浪不是笔直平移。
	float ang = (gust - 0.5) * gust_dir_variance;
	mat2 rot = mat2(vec2(cos(ang), -sin(ang)), vec2(sin(ang), cos(ang)));
	vec2 dir2 = normalize(rot * wd);

	// ---- 抖动层：sin(TIME*15 + phase)，相位来自世界坐标 hash（非 INSTANCE_ID）----
	// INSTANCE_CUSTOM.r 是烘焙时按世界格 hash 写入的，邻株天然不同步。
	float phase = INSTANCE_CUSTOM.r * TAU;
	float jitter = sin(wt * jitter_speed + phase);
	float jitter01 = 0.5 + 0.5 * jitter;                 // (-1,1) → (0,1)：只倒下回摆，不左右对称甩

	// ---- 合成弯曲量（始终 ≥0：顺风向倒下，绝不反向）----
	float bend = wind_strength * wind_enabled
		* mix(1.0 - gust_strength, 1.0, gust01)
		* mix(1.0 - jitter_strength, 1.0, jitter01);

	// ---- P9 飓风：周期门控 × 时间钟形包络 × 空间行进波前 ----
	// 周期哈希决定该周期是否出现、峰值时刻与强度倍率 —— 偶发而非每周期都来。
	float cyc = floor(wt / max(hurricane_period, 1.0));
	float local_t = fract(wt / max(hurricane_period, 1.0));
	float fire = step(0.52, cycle_hash(cyc));        // 约 48% 的周期有飓风
	float peak_at = 0.28 + 0.44 * cycle_hash(cyc + 19.0);
	float hw = max(hurricane_peak, 0.01);
	float dt = (local_t - peak_at) / hw;
	float envelope = exp(-dt * dt * 2.2);             // 钟形，峰值附近才压倒
	// 波前沿风向扫过：投影 / 波长 - 时间推进，平滑带只在波峰附近强。
	float proj = dot(origin.xz, wd);
	float front = sin((proj / max(hurricane_wavelength, 1.0)
			- wt * hurricane_speed / max(hurricane_wavelength, 1.0)) * TAU);
	float band = smoothstep(0.05, 0.85, front);
	float hurricane = hurricane_on * wind_enabled * fire * envelope * band
		* hurricane_strength * (0.75 + 0.5 * cycle_hash(cyc + 7.0));
	bend += hurricane;                               // 与常态风同向，绝不反向
	v_wind = bend;

	// ---- 三次贝塞尔剖面：p0 根(0) / p1 根+刚度 / p2 根+风向×弯曲 / p3 尖端 ----
	float it = 1.0 - t;
	float bez = 3.0 * it * it * t * stiffness
		+ 3.0 * it * t * t * 1.0
		+ t * t * t * 1.0;                                // 0→1 平滑 S 形
	// 避坑 2：位移必须乘 pow(UV.y,k)，根部才不动；否则整片像布平移。
	float weight = bez * pow(t, 1.4);
	vec3 wind_world = vec3(dir2.x, 0.0, dir2.y) * bend * weight;

	// 世界位移 → 局部位移（vec4*MODEL_MATRIX = 逆旋转，L4 同款做法）。
	VERTEX += (vec4(wind_world, 0.0) * MODEL_MATRIX).xyz;

	// 草法线向地形法线混合：实例 Y 轴即坡面法线，局部写成 UP，经实例矩阵
	// 变换后即为世界坡面法线（L4 同款）。再加一点顺风倾斜让受光随草浪变化。
	// P9：tier3 大贴片有真实 NORMAL 数组，用它与坡面法线混合，远景才有体积明暗。
	vec3 n = vec3(0.0, 1.0, 0.0);
	if (lod_tier == 3) {
		n = normalize(mix(NORMAL, vec3(0.0, 1.0, 0.0), 0.55));
	}
	n = mix(n, normalize(vec3(dir2.x, 2.0, dir2.y)), 1.0 - terrain_normal_blend);
	NORMAL = n;
}

void fragment() {
	// 任务 2 的 tier2 贴片：随距离渐强 Alpha Clip（discard 在 shadow pass 同样生效）。
	if (lod_tier == 2) {
		float d = distance(v_world, cam_pos.xz);
		float far_k = smoothstep(mid_dist, mid_dist + 14.0, d);
		float taper = mix(0.48, 0.018, UV.y) * (1.0 - 0.55 * far_k);
		if (abs(UV.x - 0.5) > taper) {
			discard;
		}
	}

	// ---- 双色梯度 + 噪声枯斑（与地表共用 fbm 的同一世界坐标）----
	vec3 col = mix(root_color, tip_color, smoothstep(0.0, 0.92, v_h));
	float patch = fbm(v_world * noise_scale + vec2(3.7, 9.2));
	float dry = smoothstep(0.55, 0.78, patch) * dry_amount;
	col = mix(col, dry_color, dry * (0.35 + 0.65 * v_h));
	col *= mix(0.88, 1.12, v_tint);

	// ---- 底部 AO：任务书写 pow(UV.y,5)，其 UV 约定为根=1；本工程根=0，
	//      故用 pow(1-UV.y,5) 表达同一“根暗尖亮”意图。----
	float ao = mix(1.0 - ao_strength, 1.0, pow(1.0 - v_h, 5.0));
	col *= ao;

	// 风越强大，草越显暗绿（L3 wind shadow，强化草浪的体积感）。
	col *= 1.0 - 0.30 * smoothstep(0.10, 0.36, v_wind);

	ALBEDO = col;
	METALLIC = 0.0;
	ROUGHNESS = 0.78;                 // 高粗糙度去塑料感
	SPECULAR = 0.18;

	// ---- 假 SSS + 菲涅尔：仅上半段（UV.y mask），根部不做 ----
	float upper = smoothstep(0.45, 0.95, v_h);
	vec3 V = normalize(VIEW);
	vec3 N = normalize(NORMAL);
	// P9：tier3 大贴片用法线贴图提供细碎明暗（远景草海不再是一整片平板）。
	// 世界坐标 UV 保证不同贴片之间法线连续，不会随实例索引跳变。
	if (lod_tier == 3) {
		vec3 nm = texture(patch_normal_tex, v_world * 0.07 + UV * 0.35).rgb * 2.0 - 1.0;
		N = normalize(N + vec3(nm.x, 0.0, nm.y) * patch_normal_strength * (0.5 + 0.5 * v_h));
	}
	if (!FRONT_FACING) {
		N = -N;
	}
	// 逆光：视线方向与太阳方向相反 ⇒ 透光最强。
	float back = pow(max(dot(V, -normalize(sun_dir)), 0.0), 2.5);
	float sss = back * upper * sss_strength;
	float fres = pow(1.0 - abs(dot(N, V)), fresnel_power) * upper * fresnel_strength;
	EMISSION += tip_color * sss + rim_color * fres;

	// ---- P0-2：tier3（far_dist~field_radius，默认 78~104m）dither 渐隐 ----
	// 硬边界会整排 pop；用屏幕空间 bayer 把远缘打散成密度渐降，露出地表草皮色。
	if (lod_tier == 3) {
		float edge = 1.0 - smoothstep(far_dist, field_radius,
				distance(v_world, cam_pos.xz));
		if (bayer4(FRAGCOORD.xy) > edge) {
			discard;
		}
	}

	// ---- P0-1 全链路大气透视 ----
	// 距离雾：与地形/水面同一 fog_near/fog_far。ALBEDO 压向 0、EMISSION 抬向雾色，
	// 让远处草在保留轮廓的同时收敛到雾色，夜间因雾色走 source_color 不会泛白。
	float fog_k = smoothstep(fog_near, fog_far, distance(v_world, cam_pos.xz));
	fog_k = floor(fog_k * 6.0 + 0.5) / 6.0;  // 与地形一致的 6 档色带量化
	ALBEDO *= (1.0 - fog_k);
	EMISSION = mix(EMISSION, fog_color, fog_k);

	ALPHA = 1.0;
}
