shader_type spatial;
render_mode unshaded, cull_disabled;

// 任务 1 验收专用：把顶点色 R（风 mask）与法线可视化。
// debug_view 0=成品绿  1=风 mask 灰度  2=平滑法线方向
uniform int debug_view = 0;

varying float v_mask;
varying vec3 v_normal;

void vertex() {
	v_mask = clamp(COLOR.r, 0.0, 1.0);
	v_normal = normalize(NORMAL);
}

void fragment() {
	vec3 root_col = vec3(0.18, 0.34, 0.15);
	vec3 tip_col = vec3(0.66, 0.84, 0.32);
	vec3 col = mix(root_col, tip_col, v_mask);
	if (debug_view == 1) {
		col = vec3(v_mask);
	} else if (debug_view == 2) {
		col = normalize(v_normal) * 0.5 + 0.5;
	} else {
		vec3 light_dir = normalize(vec3(0.4, 0.85, 0.35));
		float ndl = dot(normalize(v_normal) * (FRONT_FACING ? 1.0 : -1.0), light_dir) * 0.5 + 0.5;
		col *= mix(0.62, 1.12, ndl);
	}
	ALBEDO = col;
}
