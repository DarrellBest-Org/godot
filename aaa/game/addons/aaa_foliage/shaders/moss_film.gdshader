shader_type spatial;
// Moss lying on a surface: a thin sheet a hair above it (AaaGroundCover builds it) with the growth's density in
// COLOR.a, how far joints lead the growth in COLOR.r and its share of the probes' light in COLOR.g. It starts in the joints between tiles, closes over them
// where it is densest, and breaks up along the scan's own relief, so no edge is a soft fade. No BACKLIGHT: a sheet a
// hair off a wall would take the sun through the wall, inside the shadow map's bias.
render_mode cull_back, depth_draw_opaque, diffuse_burley, specular_schlick_ggx, alpha_to_coverage;

uniform sampler2D albedo_texture : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D height_texture : hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float scan_size = 0.7;
/// Tile size of the floor under it in metres, on the world grid (0: no joints).
uniform float joint_spacing = 0.0;
uniform float joint_width = 0.012;
uniform vec3 tint : source_color = vec3(1.0);

varying vec3 v_world;
varying vec3 v_normal;

vec2 on_plane(vec3 p, vec3 n) {
	vec3 a = abs(n);
	return a.y > 0.6 ? p.xz : (a.x > a.z ? p.zy : p.xy);
}

float hash(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash(i), hash(i + vec2(1, 0)), f.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), f.x), f.y);
}

float relief_of(vec2 p) {
	return noise(p * 330.0) * 0.45 + noise(p * 150.0) * 0.35 + noise(p * 48.0) * 0.2;
}

void vertex() {
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	vec2 at = on_plane(v_world, v_normal);
	vec2 uv = at / scan_size;
	float height = texture(height_texture, uv).r;
	float joint = 0.0;
	if (joint_spacing > 0.0) {
		vec2 f = fract(at / joint_spacing);
		vec2 edge = min(f, 1.0 - f) * joint_spacing;
		float wobble = 0.5 + noise(at * 60.0);
		joint = smoothstep(joint_width * wobble, joint_width * 0.3 * wobble, min(edge.x, edge.y));
	}
	float broken = noise(at * 9.0) * 0.5 + noise(at * 34.0) * 0.3 + noise(at * 130.0) * 0.2;
	float grown = COLOR.a * (0.72 + 1.5 * joint * COLOR.r) + (broken - 0.5) * 0.95 * smoothstep(0.0, 0.3, COLOR.a);
	ALPHA = clamp((grown - 0.5) * 6.0 + 0.5, 0.0, 1.0);
	ALPHA_SCISSOR_THRESHOLD = 0.5;
	ALPHA_ANTIALIASING_EDGE = 0.3;
	ALPHA_TEXTURE_COORDINATE = uv * vec2(textureSize(albedo_texture, 0));

	vec3 colour = texture(albedo_texture, uv).rgb * tint;
	// Thin growth and rims are dry and brown, thick growth is deep green.
	float thick = smoothstep(0.5, 1.0, grown);
	float mottled = noise(at * 5.0 + 7.0);
	ALBEDO = mix(colour * vec3(1.15, 0.85, 0.6), colour, thick) * mix(0.75, 1.5, mottled) * mix(0.7, 1.2, relief_of(at));
	ALBEDO = mix(vec3(dot(ALBEDO, vec3(0.2126, 0.7152, 0.0722))), ALBEDO, 0.8);
	// Pile: thousands of tips, a bump from the relief's slope in the surface's own plane.
	float relief = relief_of(at);
	vec2 step_size = vec2(0.0015, 0.0);
	vec2 slope = vec2(relief_of(at + step_size.xy) - relief, relief_of(at + step_size.yx) - relief);
	NORMAL_MAP = normalize(vec3(-slope.x, slope.y, 0.45)) * 0.5 + 0.5;
	NORMAL_MAP_DEPTH = 1.0;
	ROUGHNESS = 0.95;
	SPECULAR = 0.12;
	AO = mix(0.6, 1.0, relief) * COLOR.g;
	AO_LIGHT_AFFECT = 0.4;
}
