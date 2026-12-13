shader_type spatial;
render_mode unshaded, cull_back, fog_disabled;

// 装饰几何（A2 三层 LOD + A4 风场/双色板）：
// INSTANCE_CUSTOM 打包（Godot 4.7 的 MultiMesh 顶点着色器没有 INSTANCE_MATRIX，
// MODEL_MATRIX 也不携带实例变换，故用 b/a 传逐实例世界位置，distance 才能逐株算）：
//   r = 相位（世界坐标哈希 + 风向轴投影行波）
//   g = 摆幅系数(0.85~1.15)
//   b = 世界 X 相对 decor_center 的偏移（米，范围 ±1440）
//   a = 世界 Z 相对 decor_center 的偏移（米）
// 形态变体与色板偏移由 shader 从 (b,a) 哈希派生 —— 与地形 160m 哈希同源、
// 世界空间确定性，不依赖实例编号（重建/流式顺序变化不影响画面）。
uniform vec3 lit_color : source_color = vec3(0.62, 0.78, 0.40);
uniform vec3 shadow_color : source_color = vec3(0.26, 0.30, 0.48);
uniform vec3 ao_color : source_color = vec3(0.26, 0.30, 0.48);  // 接地 AO 冷紫蓝（与地表 LUT 同源）
uniform vec3 tip_color : source_color = vec3(0.74, 0.86, 0.36);
uniform vec3 alt_lit : source_color = vec3(0.58, 0.72, 0.46);
uniform vec3 alt_tip : source_color = vec3(0.68, 0.82, 0.38);
uniform vec3 sun_dir = vec3(-0.84, 0.32, -0.44);
uniform vec3 cam_pos = vec3(0.0);
uniform vec2 decor_center = vec2(0.0);
// P0-1：全链路大气透视。颜色均 : source_color（线性），雾色同空间混，勿 pow。
uniform vec3 fog_color : source_color = vec3(0.74, 0.85, 0.91);
uniform float fog_near = 120.0;
uniform float fog_far = 880.0;
uniform float sway = 0.0;
uniform float time = 0.0;
uniform float gust = 0.35;          // 阵风场强度（ToonStyle 集中调参）
uniform float fade_near = 120.0;    // 片层1开始淡出
uniform float fade_mid = 380.0;     // 片层2开始淡出
uniform float fade_far = 1100.0;    // 整体塌平消失
uniform float alpha_edge = 0.82;    // 中远景 alpha clip 渐细阈值基准
uniform vec2 wind_dir = vec2(0.82, 0.57);
uniform int debug_view = 0;         // 5=密度/LOD层
uniform float is_grass = 1.0;       // 草=1：片层 LOD+裁叶；石/树=0：仅整体淡出

varying vec3 v_wn;
varying float v_tint;
varying float v_root;
varying float v_lod;      // 0=近 1=中 2=远，调试与剪叶共用
varying float v_piece;    // 顶点色.r：草片索引 0/1/2
varying float v_side;     // 顶点色.g：片内横向 -1/0/1，用于 alpha clip 渐细
varying vec2 v_world;     // 世界 XZ，供 fragment 算接地斑驳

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
	vec2 wxz = decor_center + ic.ba;                 // 还原世界 XZ
	v_world = wxz;
	float dist = distance(vec3(wxz.x, 0.0, wxz.y), vec3(cam_pos.x, 0.0, cam_pos.z));
	float variant = fract(ic.r * 7.31);              // 形态变体（由相位派生）
	v_tint = hash21(floor(wxz / 40.0));              // 色板偏移（世界空间 40m 格）
	v_piece = is_grass > 0.5 ? COLOR.r : 0.0;
	v_side = is_grass > 0.5 ? COLOR.g : 0.0;
	v_root = clamp(VERTEX.y, 0.0, 1.0);

	// A2 三层 LOD：近景 3 片交叉 / 中景 2 片 / 远景单片；
	// 用顶点高度乘 (1-smoothstep) 塌平，层间留重叠过渡区，无 popping、无 fill 浪费。
	float piece_fade = 1.0;
	if (is_grass > 0.5) {
		if (v_piece > 1.5)      piece_fade = 1.0 - smoothstep(fade_near, fade_mid, dist);
		else if (v_piece > 0.5) piece_fade = 1.0 - smoothstep(fade_mid, fade_far * 0.85, dist);
	}
	float vanish = 1.0 - smoothstep(fade_far * 0.85, fade_far, dist);
	float h_scale = piece_fade * vanish;
	v_lod = is_grass < 0.5 ? 0.0 : (dist < fade_near ? 0.0 : (dist < fade_mid ? 1.0 : 2.0));

	vec3 v = VERTEX;
	v.y *= h_scale;

	// A4 阵风行波：沿风向轴的世界坐标投影给相位加延迟，叠一层低频阵风噪声
	// 做局部强弱起伏；根部锚定（hf=0 不动），弯曲随高度增长，保持叶长不拉伸。
	if (sway > 0.0 && h_scale > 0.001) {
		float hf = max(VERTEX.y, 0.0);
		float proj = wxz.x * wind_dir.x + wxz.y * wind_dir.y;
		float gust_n = vnoise(wxz / 150.0 + wind_dir * time * 0.05);
		float phase = ic.r + proj * 0.0042 + time * 1.7;
		float bend = sway * ic.g * (0.7 + gust * gust_n) * hf * (0.85 + 0.3 * variant);
		float a = bend * h_scale;
		// 绕根部旋转而非平移顶点：sin 分量侧弯、cos 分量收短，叶长不变。
		v.x += wind_dir.x * sin(a) * hf;
		v.z += wind_dir.y * sin(a) * hf;
		v.y = cos(a) * VERTEX.y * h_scale;
	}
	v_wn = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	VERTEX = v;
}

void fragment() {
	// A4 alpha clip：中远景随距离削窄叶面（片内横向 |side| 越大越先被裁）
	float clip_edge = mix(1.0, alpha_edge, clamp(v_lod / 2.0, 0.0, 1.0));
	if (is_grass > 0.5 && abs(v_side) > clip_edge) discard;

	float ndl = dot(normalize(v_wn), normalize(sun_dir)) * 0.5 + 0.5;
	float band = smoothstep(0.42, 0.46, ndl);

	// 双色板斑驳：每簇色相在两套叶色板间插值出 2~3 档绿。
	vec3 lit = mix(lit_color, alt_lit, v_tint);
	vec3 tip = mix(tip_color, alt_tip, v_tint);
	// 叶色沿高度 根色→尖色 lerp
	vec3 leaf = mix(lit, tip, smoothstep(0.0, 0.9, v_root));
	vec3 col = mix(shadow_color, leaf, band);

	// 根部与地表共用同一低频扰动色，消掉草/地接缝
	float ground_patch = vnoise(v_world / 95.0);
	col *= mix(0.94, 1.04, ground_patch);
	// 接地 AO：根部向色板暗部（冷紫蓝）压一档，而非 albedo*0.5
	float ao = smoothstep(0.0, 0.35, v_root);
	col = mix(ao_color * 0.9, col, ao);

	// P0-1：距离雾（6 档量化与地形一致）。树石本体随距离收敛到主题雾色。
	float fog_k = smoothstep(fog_near, fog_far,
			distance(v_world, cam_pos.xz));
	fog_k = floor(fog_k * 6.0 + 0.5) / 6.0;
	col = mix(col, fog_color, fog_k);

	if (debug_view == 5) col = vec3(v_lod / 2.0, v_tint, v_piece / 2.0);  // 密度/LOD层
	ALBEDO = col;
}
