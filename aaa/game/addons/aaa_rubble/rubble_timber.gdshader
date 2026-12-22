// Broken timber in a heap: a scanned wood grain along the piece, paler where it snapped, dirtied like the rubble round
// it. COLOR.r is a per-piece random, COLOR.g how freshly broken the wood is there (1 at a splintered end); UV2.x is the
// height above the heap or floor (m).
shader_type spatial;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2D wood_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform sampler2D wood_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D wood_arm : filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform vec3 tint : source_color = vec3(0.86, 0.72, 0.58);
uniform vec3 split_color : source_color = vec3(0.62, 0.47, 0.31);

varying vec3 world_pos;
varying vec3 world_normal;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
}

void fragment() {
	vec3 p = world_pos + COLOR.r * 17.0;
	float broad = fbm(p * 6.0);
	float fine = fbm(p * 45.0);
	vec3 wood = texture(wood_albedo, UV).rgb;
	vec3 arm = texture(wood_arm, UV).rgb;
	vec3 albedo = wood * tint * (0.6 + 0.7 * COLOR.r);
	float split = COLOR.g * smoothstep(0.3, 0.6, fine + 0.3 * COLOR.g);
	albedo = mix(albedo, split_color * (0.4 + dot(wood, vec3(1.0))), split * 0.6);
	float rough = clamp(arm.g, 0.6, 1.0);
	float water;
	float occlusion = weather(albedo, rough, normalize(world_normal), world_pos, broad, fine, COLOR.r, 0.0, UV2.x, 0.7, water);
	ALBEDO = albedo;
	ROUGHNESS = rough;
	SPECULAR = mix(0.3 * (1.0 - 0.7 * wetness), 0.5, water);
	NORMAL_MAP = texture(wood_normal, UV).rgb;
	NORMAL_MAP_DEPTH = mix(1.3, 0.5, water);
	AO = occlusion * arm.r;
	AO_LIGHT_AFFECT = 0.6;
}
