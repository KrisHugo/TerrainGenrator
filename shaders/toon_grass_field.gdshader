shader_type spatial;
render_mode unshaded, cull_disabled, fog_disabled, depth_draw_opaque;

// P5 连片草地：近景高密度草丛。
// 与 P4-A 稀疏草装饰（toon_decor.gdshader）分开：那一层是"零星单株"，
// 这一层每簇 7 片叶、格距约 1.9m，相邻草簇互相交叠，才形成连续草海。
// INSTANCE_CUSTOM 沿用同一套世界空间打包：
//   r = 世界坐标哈希 + 风向投影行波得到的相位
//   g = 摆幅系数
//   b/a = 世界 XZ 相对 field_center 的偏移（米）
// 色板偏移、形态变体全部从世界坐标派生，不依赖实例编号/重建顺序。
// P1-2：field_center 现在是【固定世界原点 (0,0)】而非玩家中心 —— chunk 一旦
// 生成就世界锚定，recentre 只增删改视窗内的 chunk，不再全量重建上传。

uniform vec3 root_color : source_color = vec3(0.24, 0.42, 0.22);
uniform vec3 tip_color : source_color = vec3(0.76, 0.86, 0.36);
uniform vec3 alt_root : source_color = vec3(0.30, 0.48, 0.26);
uniform vec3 alt_tip : source_color = vec3(0.66, 0.82, 0.34);
uniform vec3 shadow_color : source_color = vec3(0.26, 0.30, 0.48);
uniform vec3 ao_color : source_color = vec3(0.18, 0.24, 0.42);
uniform vec3 sun_dir = vec3(-0.84, 0.32, -0.44);
uniform vec3 cam_pos = vec3(0.0);
uniform vec2 field_center = vec2(0.0);
// P0-1：全链路大气透视。本 shader 颜色均为 : source_color（线性空间），
// 雾色必须同空间混，禁止 pow(2.2)（P8 夜间泛白教训）。
uniform vec3 fog_color : source_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform float sway = 0.24;
uniform float gust = 0.42;
uniform float time = 0.0;
uniform float fade_near = 90.0;   // 外层叶片开始收起
uniform float fade_mid = 165.0;   // 中层叶片开始收起
uniform float fade_far = 190.0;   // 整簇塌平消失
uniform float blade_count = 20.0; // 每块草皮叶片数（LOD 分层按比例）
uniform int debug_view = 0;       // 6=草地层（LOD/覆盖/叶片编号）

// P9 偶发飓风（与 grass_wind.gdshader 同一组参数，保证两层草海同步被压倒）
uniform float hurricane_on = 0.0;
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
	vec2 wxz = field_center + ic.ba;
	v_world = wxz;
	float dist = distance(vec3(wxz.x, 0.0, wxz.y), vec3(cam_pos.x, 0.0, cam_pos.z));

	v_blade = COLOR.r;   // 0..6：每簇叶片编号
	v_root = clamp(VERTEX.y, 0.0, 1.0);
	v_tint = hash21(floor(wxz / 42.0));
	v_variant = fract(ic.r * 7.31);

	// 三层连续塌平：外层叶先收，中层后收，最后整簇消失。
	// 相邻层有重叠过渡，不出现"一排突然断掉"的 popping。
	float layer = 1.0;
	float q = v_blade / max(blade_count - 1.0, 1.0);
	if (q > 0.62)      layer = 1.0 - smoothstep(fade_near, fade_mid, dist);
	else if (q > 0.30) layer = 1.0 - smoothstep(fade_mid * 0.82, fade_far * 0.92, dist);
	// P1-2：field_center 固定为世界原点，ic.ba 即世界 XZ；边缘淡出改用相对相机距离，
	// 不再依赖会随 recentre 变化的 center，chunk 得以世界锚定复用。
	float edge = 1.0 - smoothstep(fade_far * 0.72, fade_far, dist);
	float vanish = 1.0 - smoothstep(fade_far * 0.86, fade_far, dist);
	float h_scale = clamp(layer * edge * vanish, 0.0, 1.0);
	v_layer = h_scale;

	vec3 v = VERTEX;
	if (h_scale < 0.01) {
		// 退化成一个点：比贴在地面上的扁三角更干净，不产生 z-fighting。
		v = vec3(0.0, -100.0, 0.0);
	} else {
		v.y *= h_scale;
		// 世界空间阵风行波：风向投影给相位加延迟，前线不是整片同步摆。
		// 低频 gust 噪声做局部强弱，单叶再加 COLOR.b 的固定偏移打散同步感。
		if (sway > 0.0) {
			float hf = max(VERTEX.y, 0.0);
			float proj = wxz.x * wind_dir.x + wxz.y * wind_dir.y;
			float gust_n = vnoise(wxz / 150.0 + wind_dir * time * 0.05);
			float phase = ic.r + proj * 0.0042 + time * 1.7 + COLOR.b * TAU;
			float bend = sway * ic.g * (0.68 + gust * gust_n) * hf * (0.85 + 0.3 * v_variant);
			// P9：与高密度草海同式的偶发飓风包络（周期门控 × 钟形 × 行进波前）。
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
				// 场层叶片更短，压倒量按 sway 比例缩放，避免过度穿地。
				bend += hurricane_strength * fire * env * band
					* (0.75 + 0.5 * h2) * hf * 0.30;
			}
			float a = bend * h_scale;
			// 绕根部旋转：sin 侧弯、cos 收短，叶长不拉伸。
			v.x += wind_dir.x * sin(a) * hf;
			v.z += wind_dir.y * sin(a) * hf;
			v.y = cos(a) * VERTEX.y * h_scale;
		}
	}
	v_wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	VERTEX = v;
}

void fragment() {
	float facing = FRONT_FACING ? 1.0 : -1.0;
	float ndl = dot(normalize(v_wn) * facing, normalize(sun_dir)) * 0.5 + 0.5;
	float band = smoothstep(0.42, 0.47, ndl);

	vec3 root = mix(root_color, alt_root, v_tint);
	vec3 tip = mix(tip_color, alt_tip, v_tint);
	vec3 leaf = mix(root, tip, smoothstep(0.02, 0.92, v_root));
	vec3 col = mix(shadow_color, leaf, band);

	// 叶间明暗：相邻叶片用确定性的 0.92~1.06 乘色，形成草丛内部层次。
	col *= mix(0.92, 1.06, fract(v_blade * 0.37));
	// 与地表共用 95m 低频扰动，消掉草/地接缝。
	float ground_patch = vnoise(v_world / 95.0);
	col *= mix(0.93, 1.05, ground_patch);
	// 根部接地 AO：只混 18% 冷紫蓝暗部，避免每株脚下出现一坨黑斑。
	vec3 grounded = mix(col, ao_color, 0.18);
	col = mix(grounded, col, smoothstep(0.0, 0.20, v_root));

	// P0-1：距离雾，按 6 档量化与地形/草海同一套色带，避免远环接缝。
	float fog_k = smoothstep(fog_near, fog_far,
			distance(v_world, cam_pos.xz));
	fog_k = floor(fog_k * 6.0 + 0.5) / 6.0;
	col = mix(col, fog_color, fog_k);

	if (debug_view == 6) col = vec3(v_layer, v_tint, v_blade / max(blade_count - 1.0, 1.0));
	ALBEDO = col;
}
