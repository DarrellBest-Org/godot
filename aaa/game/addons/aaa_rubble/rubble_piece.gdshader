// Scanned broken pieces (rubble_piece_set.gd): the scan's own colours, with the painted face or the clay turned to the
// piece's colour, then the dust, dirt and water every piece of a heap takes. Same instance data as rubble_kit.gdshader.
shader_type spatial;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2D piece_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D piece_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D piece_orm : filter_linear_mipmap_anisotropic, repeat_disable;
// The colour the finish has in the scan. The piece's colour divided by this multiplies it.
uniform vec3 scan_color : source_color = vec3(0.81);
// 1: only strong colour is the finish (clay), so grey mortar on it keeps its own.
uniform float finish_is_saturated : hint_range(0.0, 1.0) = 0.0;

varying vec3 world_pos;
varying vec3 world_normal;
varying vec3 finish;
varying float finished;
varying float piece_random;
varying float depth;
varying float above_ground;

void vertex() {
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	piece_random = INSTANCE_CUSTOM.y;
	depth = INSTANCE_CUSTOM.z;
	above_ground = INSTANCE_CUSTOM.w + world_pos.y - MODEL_MATRIX[3].y;
	// Vertex colour is white on the finish and black elsewhere; the engine has multiplied the piece's colour by it.
	finished = step(0.001, max(COLOR.r, max(COLOR.g, COLOR.b)));
	finish = to_linear(COLOR.rgb);
}

void fragment() {
	vec3 p = world_pos + piece_random * 17.0;
	float broad = fbm(p * 6.0);
	float fine = fbm(p * 45.0);
	vec3 albedo = texture(piece_albedo, UV).rgb;
	vec3 orm = texture(piece_orm, UV).rgb;
	float high = max(albedo.r, max(albedo.g, albedo.b));
	float low = min(albedo.r, min(albedo.g, albedo.b));
	float strong = smoothstep(0.3, 0.6, (high - low) / max(high, 0.001));
	albedo *= mix(vec3(1.0), finish / max(scan_color, vec3(0.01)), finished * mix(1.0, strong, finish_is_saturated));
	float rough = orm.g;
	float water;
	float occlusion = weather(albedo, rough, normalize(world_normal), world_pos, broad, fine, piece_random, depth, above_ground, 1.0, water);
	NORMAL_MAP = texture(piece_normal, UV).rgb;
	NORMAL_MAP_DEPTH = mix(1.0, 0.35, water);
	ALBEDO = min(albedo, vec3(0.85));
	ROUGHNESS = rough;
	SPECULAR = mix(0.35 * (1.0 - 0.7 * wetness), 0.5, water);
	AO = occlusion * orm.r;
	AO_LIGHT_AFFECT = 0.6;
}
