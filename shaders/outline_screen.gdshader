shader_type canvas_item;
render_mode blend_mix;

// 屏幕空间轮廓补充：对颜色做 Sobel，抓内轮廓与物体交叠。
// 外轮廓由装饰几何的 inverted hull 负责，两者叠加。
uniform sampler2D screen_tex : hint_screen_texture, repeat_disable, filter_linear;
uniform vec3 ink = vec3(0.10, 0.12, 0.20);
uniform float strength = 0.55;
uniform float time = 0.0;

float lum(vec3 c) {
	return dot(c, vec3(0.299, 0.587, 0.114));
}

float hash21(vec2 p) {
	return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123);
}

void fragment() {
	vec2 px = SCREEN_PIXEL_SIZE;
	vec2 uv = SCREEN_UV;
	float tl = lum(texture(screen_tex, uv + px * vec2(-1.0, -1.0)).rgb);
	float tc = lum(texture(screen_tex, uv + px * vec2( 0.0, -1.0)).rgb);
	float tr = lum(texture(screen_tex, uv + px * vec2( 1.0, -1.0)).rgb);
	float ml = lum(texture(screen_tex, uv + px * vec2(-1.0,  0.0)).rgb);
	float mr = lum(texture(screen_tex, uv + px * vec2( 1.0,  0.0)).rgb);
	float bl = lum(texture(screen_tex, uv + px * vec2(-1.0,  1.0)).rgb);
	float bc = lum(texture(screen_tex, uv + px * vec2( 0.0,  1.0)).rgb);
	float br = lum(texture(screen_tex, uv + px * vec2( 1.0,  1.0)).rgb);
	float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
	float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
	float edge = sqrt(gx * gx + gy * gy);
	// 手绘粗细抖动：沿屏幕格做低频噪声调制，避免纯等宽的 CG 味。
	float wobble = 0.85 + 0.3 * hash21(floor(uv / px / 9.0) + floor(time * 2.0));
	float a = smoothstep(0.22, 0.48, edge * wobble) * strength;
	COLOR = vec4(ink, a);
}
