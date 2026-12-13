shader_type spatial;
render_mode unshaded, cull_disabled;

// 任务 2 三层 LOD 草：t0 完整十字 / t1 简化三片 / t2 贴片 + Alpha Clip。
// INSTANCE_CUSTOM: r=相位  g=色调变体  b/a=世界 XZ 相对 field_origin（米）
uniform int lod_tier = 0;
uniform float near_dist = 15.0;
uniform float mid_dist = 40.0;
uniform vec2 field_origin = vec2(0.0);
uniform vec3 cam_pos = vec3(0.0);

varying float v_mask;
varying float v_tint;
varying vec2 v_world;

void vertex() {
	v_mask = clamp(COLOR.r, 0.0, 1.0);
	v_tint = clamp(INSTANCE_CUSTOM.g, 0.0, 1.0);
	v_world = field_origin + INSTANCE_CUSTOM.ba;
	vec3 v = VERTEX;
	// 整片草浪：世界相位 + 逐株相位，尖端摆幅大、根部不动。
	float wave = sin(v_world.x * 0.035 + v_world.y * 0.021 + TIME * 1.6 + INSTANCE_CUSTOM.r * 6.2831853);
	v.x += wave * 0.055 * v_mask * v_mask;
	v.z += wave * 0.03 * v_mask * v_mask;
	VERTEX = v;
}

void fragment() {
	if (lod_tier == 2) {
		// 越远 alpha clip 越强：贴片被裁得越细，最后自然消失。
		float d = distance(v_world, cam_pos.xz);
		float far_k = smoothstep(mid_dist, mid_dist + 14.0, d);
		float taper = mix(0.48, 0.018, UV.y) * (1.0 - 0.55 * far_k);
		if (abs(UV.x - 0.5) > taper) {
			discard;
		}
	}
	vec3 root_col = vec3(0.16, 0.31, 0.13);
	vec3 tip_col = vec3(0.62, 0.80, 0.28);
	vec3 col = mix(root_col, tip_col, smoothstep(0.0, 0.9, v_mask));
	col *= mix(0.88, 1.12, v_tint);
	ALBEDO = col;
}
