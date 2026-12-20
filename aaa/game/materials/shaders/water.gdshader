// Shallow stagnant water: murky with depth, slow ripples, clear at glancing angles only by reflection.
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, shadows_disabled;

#include "surface_common.gdshaderinc"

uniform vec3 shallow_color : source_color = vec3(0.16, 0.22, 0.16);
uniform vec3 deep_color : source_color = vec3(0.04, 0.07, 0.05);
uniform float murk_depth = 0.35;
uniform float ripple : hint_range(0.0, 1.0) = 0.25;
uniform sampler2D depth_texture : hint_depth_texture, repeat_disable, filter_nearest;

varying vec3 world_pos;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	float raw = texture(depth_texture, SCREEN_UV).r;
	vec4 behind = INV_PROJECTION_MATRIX * vec4(SCREEN_UV * 2.0 - 1.0, raw, 1.0);
	float thickness = max(0.0, VERTEX.z - behind.z / behind.w);
	float murk = 1.0 - exp(-thickness / murk_depth);

	vec2 drift = vec2(TIME * 0.03, TIME * 0.021);
	float h = fbm2(world_pos.xz * 1.7 + drift, 3) + 0.5 * fbm2(world_pos.xz * 4.3 - drift * 1.6, 3);
	NORMAL = bump_normal(VERTEX, NORMAL, h * 0.004 * ripple);

	float scum = smoothstep(0.55, 0.75, fbm2(world_pos.xz * 0.9 + 2.0, 4));
	ALBEDO = mix(mix(shallow_color, deep_color, murk), vec3(0.20, 0.22, 0.12), scum * 0.5);
	ROUGHNESS = mix(0.02, 0.35, scum);
	METALLIC = 0.0;
	SPECULAR = 0.6;
	ALPHA = clamp(0.35 + 0.6 * murk + 0.3 * scum, 0.0, 1.0);
}
