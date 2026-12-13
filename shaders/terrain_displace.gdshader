shader_type spatial;
render_mode cull_back;

// 地形顶点位移：静态网格 + 烘焙纹理。
// data_tex.rgb = (基础高度, ocean, gx, gz)，color_tex.rgb = 原始群系色。
// 海面间隙偏移在顶点阶段完成：共边半径处间隙为常数，因此不会破坏 T-junction 吸附。
uniform sampler2D data_tex : filter_nearest, repeat_disable;
uniform sampler2D color_tex : filter_nearest, repeat_disable;
uniform float vex = 1.0;
uniform float gap_near = 2.4;
uniform float gap_far = 40.0;
uniform float gap_r0 = 1440.0;
uniform float gap_r1 = 5760.0;

varying vec3 v_col;

void vertex() {
	vec4 d = texture(data_tex, UV);
	float h = d.r;
	float ocean = d.g;
	vec2 grad = d.ba;

	// 环节点位于吸附中心，VERTEX.xz 就是相对中心的局部坐标。
	float r = max(abs(VERTEX.x), abs(VERTEX.z));
	float t = clamp((r - gap_r0) / (gap_r1 - gap_r0), 0.0, 1.0);
	t = t * t * (3.0 - 2.0 * t);
	float gap = mix(gap_near, gap_far, t);

	VERTEX.y = h * vex - ocean * gap;
	NORMAL = normalize(vec3(-grad.x, 1.0, -grad.y));
	v_col = texture(color_tex, UV).rgb;
}

void fragment() {
	ALBEDO = v_col;
	ROUGHNESS = 0.94;
	METALLIC = 0.0;
}
