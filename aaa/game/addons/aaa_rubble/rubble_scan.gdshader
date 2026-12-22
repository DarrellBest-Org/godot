// Rubble lumps from photogrammetry scans: the scan's shape, relief and mottling, with its colour replaced by the
// piece's own (instance colour), so one grey rock scan serves as concrete, mortar or stone. Same instance data as
// rubble_kit.gdshader.
shader_type spatial;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2D scan_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D scan_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D scan_arm : filter_linear_mipmap_anisotropic, repeat_enable;

varying vec3 world_pos;
varying vec3 world_normal;
varying vec3 finish;
varying float piece_random;
varying float depth;
varying float above_ground;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	piece_random = INSTANCE_CUSTOM.y;
	depth = INSTANCE_CUSTOM.z;
	above_ground = INSTANCE_CUSTOM.w + world_pos.y - MODEL_MATRIX[3].y;
	finish = to_linear(COLOR.rgb);
}

void fragment() {
	vec3 p = world_pos + piece_random * 17.0;
	float broad = fbm(p * 6.0);
	float fine = fbm(p * 45.0);
	// The smallest mip is the scan's mean colour: dividing by it leaves the mottling.
	float mean = dot(textureLod(scan_albedo, vec2(0.5), 12.0).rgb, vec3(0.333));
	float mottle = dot(texture(scan_albedo, UV).rgb, vec3(0.333)) / max(mean, 0.02);
	vec3 arm = texture(scan_arm, UV).rgb;
	vec3 albedo = finish * clamp(mix(1.0, mottle, 1.4), 0.25, 1.9);
	float rough = clamp(arm.g, 0.6, 1.0);
	float water;
	float occlusion = weather(albedo, rough, normalize(world_normal), world_pos, broad, fine, piece_random, depth, above_ground, 1.0, water);
	NORMAL_MAP = texture(scan_normal, UV).rgb;
	NORMAL_MAP_DEPTH = mix(1.2, 0.3, water);
	ALBEDO = albedo;
	ROUGHNESS = rough;
	SPECULAR = mix(0.35 * (1.0 - 0.7 * wetness), 0.5, water);
	AO = occlusion * arm.r;
	AO_LIGHT_AFFECT = 0.6;
}
