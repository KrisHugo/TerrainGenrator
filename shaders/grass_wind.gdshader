shader_type spatial;
// 任务 3 + 任务 4：整片草浪 + 风格化光照。
// 参考已读：L2 Spatial Shader / L3 my-grass / L4 Stylized Multimesh Grass / L6 Fresnel。
render_mode cull_disabled, depth_prepass_alpha;

// ---- 逐株数据（由 GrassScatter 写入 MultiMesh.INSTANCE_CUSTOM）----
// r = 逐株相位种子（烘焙时由世界格 hash），g = 色调变体，b/a = 绝对世界 XZ。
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
// S1 风格化草影：自身两阶丛影（世界低频斑块，随风缓慢漂移），零额外 pass。
uniform float self_shadow_strength = 0.28; // 丛影最大压暗幅度
uniform float self_shadow_scale = 0.21;    // 世界频率（1/m，约 5m 一簇）
uniform float self_shadow_sway = 0.42;     // 随风漂移速度（米/秒 等价）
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
// P2：300m 远景大贴片带 —— 在 78~104m 段与 tier3 交叉淡入，260~300m 淡出到草皮色带。
uniform float far_band_in = 78.0;
uniform float far_band_in_full = 104.0;
uniform float far_band_out_start = 252.0;
uniform float far_band_out = 300.0;
// P9：tier3 远景贴片的切线空间法线贴图（由 GrassScatter 程序生成，无外部资源）
uniform sampler2D patch_normal_tex : hint_default_white, repeat_enable;
uniform float patch_normal_strength = 0.55;

// ---- 任务 2 保留：LOD 贴片裁切 ----
uniform int lod_tier = 0;
uniform float near_dist = 15.0;
uniform float mid_dist = 40.0;
uniform vec2 field_origin = vec2(0.0);
uniform vec3 cam_pos = vec3(0.0);

// ---- P10（P1）：四档显卡常驻环带 ----
// MultiMesh 实例编号 → (格索引, 格内席位)：格索引查该档 N×1 配额表得到相对相机格的
// 偏移 (dx,dz) 与该格配额 n0；格内席位 k×stride 是同一序列的 LOD 子集起点。
// 位置/朝向/高度/色调全部由世界格整数 hash + 高度网格纹理现算（与 CPU quota 点集
// 逐式一致）。实例缓冲启动传一次，移动时只更新很小的配额纹理与 gpu_cam_cell。
uniform float gpu_mode = 0.0;
uniform int gpu_seed = 1337;
uniform float gpu_tile = 8.0;
uniform vec2 gpu_cam_cell = vec2(0.0, 0.0);
uniform sampler2D gpu_grid_tex : filter_nearest, repeat_disable;   // n×n RGBAF: y, nx, nz, growth
uniform sampler2D gpu_ring_tex : filter_nearest, repeat_disable;   // N×1 RGBAF: (dx, dz, n0, 1)
uniform sampler2D gpu_perm_tex : filter_nearest, repeat_disable;   // 1600×4 RGBAF: 4 份置换表
uniform int gpu_stride = 1;       // 本档下标步长（1/2/10/30）
uniform int gpu_seats = 1600;     // 本档每格实例池席位 ceil(1600/stride)
uniform int gpu_ring_cells = 25;  // 本档环带格数（配额纹理宽度）
uniform vec2 gpu_grid_origin = vec2(0.0, 0.0);
uniform vec2 gpu_grid_inv = vec2(1.0, 1.0);
uniform float gpu_grid_n = 2.0;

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

// ---------- P10 GPU 常驻层的整数哈希（与 TerrainKernel.hash2 逐位一致）----------
uint gpu_hash_bits(int ix, int iz, int seed) {
	uint h = uint(ix) * 374761393u + uint(iz) * 668265263u + uint(seed) * 1442695041u;
	h = (h ^ (h >> 13u)) * 1274126177u;
	return h ^ (h >> 16u);
}

float gpu_hash2(int ix, int iz, int seed) {
	return float(gpu_hash_bits(ix, iz, seed)) / 4294967295.0;
}

// GDScript round(): 0.5 远离零取整；GLSL round() 对 .5 的行为由实现定，这里显式写死。
float gpu_round(float x) {
	return x >= 0.0 ? floor(x + 0.5) : -floor(-x + 0.5);
}

// CPU 的 round(世界坐标×10)：世界坐标为负时 .5 必须向负方向取整（远离零）。
// 世界坐标 = 格号×格宽 + 格内偏移（米）；格号×(格宽×10) 是精确整数，只对格内偏移取整。
// P2：格宽按档给（近景 8m / 远带 24m），所以 tile10 由 gpu_tile 传入。
int gpu_world_key(int cell_i, float inner_m, int tile10) {
	int base = cell_i * tile10;
	return cell_i >= 0 ? base + int(floor(inner_m * 10.0 + 0.5))
			: base - int(floor(0.5 - inner_m * 10.0));
}

void vertex() {
	float wt = time_override >= 0.0 ? time_override : TIME;  // 矩阵回归可冻结
	float t = clamp(UV.y, 0.0, 1.0);
	v_h = t;
	// 逐株数据：非 GPU 档来自实例自定义数据；GPU 档由世界格 + 序号现算。
	float phase_r = INSTANCE_CUSTOM.r;
	float tint_g = INSTANCE_CUSTOM.g;
	vec2 wpos = field_origin + INSTANCE_CUSTOM.ba;
	vec3 origin;
	vec3 up_n = vec3(0.0, 1.0, 0.0);
	bool gpu_invalid = false;

	if (gpu_mode > 0.5) {
		// 四档统一环带：实例池 = 环带格数 × gpu_seats。ci 是环带格索引，k 是格内席位。
		int iid = INSTANCE_ID;
		int k = iid % gpu_seats;
		int ci = iid / gpu_seats;
		vec4 rin = textureLod(gpu_ring_tex, vec2((float(ci) + 0.5) / float(gpu_ring_cells), 0.5), 0.0);
		ivec2 rel = ivec2(int(floor(rin.r + 0.5)), int(floor(rin.g + 0.5)));
		ivec2 wc = ivec2(int(floor(gpu_cam_cell.x + 0.5)),
				int(floor(gpu_cam_cell.y + 0.5))) + rel;
		int n0 = int(floor(rin.b + 0.5));
		int kk = k * gpu_stride;
		if (kk >= n0) {
			// 超出该格配额：不在这里 return（Godot 禁止 vertex 里 return），
			// 记标志后整株折成一点并跳过风/纹理计算。
			gpu_invalid = true;
			origin = vec3(0.0);
		} else {
			// 位置：与 CPU quota 点集完全同式（置换表 + 偏移 + 抖动）。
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
			// 姿态 hash 用 round(世界坐标×10)：CPU 点集先把位置存成 float32 世界坐标再 ×10 取整
			// （94000 量级下 ulp≈0.0078，×10 后 0.078，必须先在 float32 世界坐标上落地再减掉
			// 格原点，才能和 CPU 落在同一边）；负格 .5 方向由 gpu_world_key 处理。
			int tile10 = int(floor(gpu_tile * 10.0 + 0.5));
			int kx = gpu_world_key(wc.x, wx - float(wc.x) * gpu_tile, tile10);
			int kz = gpu_world_key(wc.y, wz - float(wc.y) * gpu_tile, tile10);

			// 高度(y) / 坡面法线(nx,nz) / 生长因子：65×65 网格纹理手动双线性，同 _grid_query_hg。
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
			if (dot(right, right) < 0.0001) {
				right = vec3(0.0, 0.0, -1.0) - up * up.z;
			}
			right = normalize(right);
			// Vector3.rotated(up, yaw) 的 Rodrigues 展开。
			float cy = cos(yaw);
			float sy = sin(yaw);
			right = right * cy + cross(up, right) * sy + up * dot(up, right) * (1.0 - cy);
			vec3 forward = normalize(cross(up, right));
			float s = (0.8 + gpu_hash2(kx + 101, kz * 3 - 17, gpu_seed + 24) * 0.4) * gv.a;

			origin = vec3(wx, wy, wz);
			// 实例矩阵为恒等（缓冲零变换），本地顶点直接摆到世界坐标。
			VERTEX = right * VERTEX.x + (up * s) * VERTEX.y + forward * VERTEX.z + origin;
			phase_r = gpu_hash2(kx + 5, kz * 13, gpu_seed + 25);
			tint_g = gpu_hash2(kx + 9, kz * 17, gpu_seed + 26);
			wpos = vec2(wx, wz);
			up_n = up;
		}
	} else {
		// 实例原点（世界坐标）—— 整株共用一阵风，叶片不会被撕开。
		origin = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
	}
	v_tint = clamp(tint_g, 0.0, 1.0);
	v_world = wpos;

	if (gpu_invalid) {
		VERTEX = vec3(0.0);
		NORMAL = vec3(0.0, 1.0, 0.0);
		v_wind = 0.0;
	} else {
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
			+ vec2(phase_r * 0.0);                          // 相位不参与阵风（保持连片）
		float gust = fbm(gust_uv + vec2(11.3, 7.1));
		float gust01 = smoothstep(0.22, 0.62, gust);         // 风带（可辨的推进波前）

		// 阵风微调风向，让草浪不是笔直平移。
		float ang = (gust - 0.5) * gust_dir_variance;
		mat2 rot = mat2(vec2(cos(ang), -sin(ang)), vec2(sin(ang), cos(ang)));
		vec2 dir2 = normalize(rot * wd);

		// ---- 抖动层：sin(TIME*15 + phase)，相位来自世界坐标 hash（非 INSTANCE_ID）----
		// phase_r 是烘焙时按世界坐标 hash 写入的，邻株天然不同步。
		float phase = phase_r * TAU;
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

		// 世界位移 → 局部位移（vec4*MODEL_MATRIX = 逆旋转，L4 同款做法；GPU 档模型矩阵为恒等）。
		VERTEX += (vec4(wind_world, 0.0) * MODEL_MATRIX).xyz;

		// 草法线向地形法线混合：非 GPU 档实例 Y 轴即坡面法线，局部写成 UP 经实例矩阵变换，
		// 再加一点顺风倾斜让受光随草浪变化；GPU 档直接就是世界坡面法线。
		// P9：tier3 大贴片有真实 NORMAL 数组，用它与坡面法线混合，远景才有体积明暗。
		vec3 n = (gpu_mode > 0.5) ? normalize(up_n) : vec3(0.0, 1.0, 0.0);
		if (lod_tier >= 3) {
			n = normalize(mix(NORMAL, vec3(0.0, 1.0, 0.0), 0.55));
		}
		n = mix(n, normalize(vec3(dir2.x, 2.0, dir2.y)), 1.0 - terrain_normal_blend);
		NORMAL = n;
	}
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

	// ---- S1 草自身暗部：两阶丛影（世界低频）+ 叶层根部更暗，随风轻摆 ----
	// 与地形色阶同口径：不连续渐变，两档色块 + 硬边，避免整片草海像一块平涂布。
	float s1t = time_override >= 0.0 ? time_override : TIME;
	vec2 sswd = wind_direction.xz;
	if (dot(sswd, sswd) < 0.0001) {
		sswd = vec2(1.0, 0.0);
	}
	sswd = normalize(sswd);
	vec2 ssp = v_world * self_shadow_scale + sswd * (s1t * self_shadow_sway);
	float sc1 = noise2(ssp + vec2(4.3, 8.1));
	float sc2 = noise2(ssp * 2.15 - sswd * (s1t * self_shadow_sway * 1.4) + vec2(9.7, 1.3));
	float sclump = sc1 * 0.66 + sc2 * 0.34;
	float sc_l1 = smoothstep(0.47, 0.535, sclump);
	float sc_l2 = smoothstep(0.66, 0.725, sclump);
	float sdrop = (0.62 * sc_l1 + 0.38 * sc_l2) * self_shadow_strength;
	// 根部/内叶比上梢更暗；风大时丛影略重（与地面草影同步摆动）。
	sdrop *= mix(1.0, 0.62, smoothstep(0.35, 0.95, v_h));
	sdrop *= 0.88 + 0.24 * smoothstep(0.15, 0.70, v_wind);
	col *= 1.0 - sdrop;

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
	if (lod_tier >= 3) {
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
	} else if (lod_tier == 4) {
		// P2：300m 远带：与 tier3 淡出区同段交叉（bayer 反相，漏缝互补），远端淡出交给草皮色带/雾。
		float d4 = distance(v_world, cam_pos.xz);
		float appear = smoothstep(far_band_in, far_band_in_full, d4);
		float fade = 1.0 - smoothstep(far_band_out_start, far_band_out, d4);
		float vis = appear * fade;
		float b4 = bayer4(FRAGCOORD.xy);
		if (b4 <= 1.0 - vis) {
			discard;
		}
		// 大贴片单四边形轮廓：按 UV.x 切 6 株草簇，尖顶 + 高低错落（世界坐标给每株相位）。
		float bx = UV.x * 6.0;
		float bi = floor(bx);
		float lx = fract(bx) - 0.5;
		float bp = gpu_hash2(int(bi) + int(floor(v_world.x * 0.25)) * 3,
				int(floor(v_world.y * 0.25)) - int(bi) * 7, 417);
		float bh = 0.62 + 0.38 * bp;
		float prof = 1.0 - pow(abs(lx) * 2.0, 1.6);
		if (UV.y > bh * (0.55 + 0.45 * prof)) {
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
