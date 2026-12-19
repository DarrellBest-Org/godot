// Old window glass: clear where clean, frosted and more opaque under dust and dried run-off.
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_disabled, shadows_disabled;

#include "surface_common.gdshaderinc"

uniform vec3 tint : source_color = vec3(0.62, 0.72, 0.68);
uniform float dirt : hint_range(0.0, 1.0) = 0.6;

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	vec2 side = box_project(world_pos, normalize(world_normal));
	float film = fbm2(side * 2.5, 4);
	float runs = fbm2(vec2(side.x * 22.0, side.y * 0.8), 3);
	float grime = clamp(dirt * (0.35 + 0.9 * film * film + 0.5 * smoothstep(0.5, 0.8, runs)), 0.0, 1.0);
	float fresnel = pow(1.0 - clamp(dot(normalize(NORMAL), normalize(VIEW)), 0.0, 1.0), 4.0);

	ALBEDO = mix(tint * 0.25, vec3(0.42, 0.40, 0.33), grime);
	ROUGHNESS = mix(0.04, 0.7, grime);
	METALLIC = 0.0;
	SPECULAR = 0.5;
	ALPHA = clamp(mix(0.10, 0.72, grime) + fresnel * 0.5, 0.0, 1.0);
}
