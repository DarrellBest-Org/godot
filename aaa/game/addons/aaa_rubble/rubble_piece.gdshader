// Scanned broken pieces (rubble_piece_set.gd): the scan's own colours, with the painted face or the clay turned to the
// piece's colour, then the dust, dirt and water every piece of a heap takes. Same instance data as rubble_kit.gdshader, but
// custom data X is the shape's number in its set. The mesh has no shape of its own: UV says which corner of which version to
// draw, and the corner comes from `piece_shapes` (made by rubble_piece_set.gd, which describes it).
shader_type spatial;

#include "res://addons/aaa_rubble/rubble_common.gdshaderinc"

uniform sampler2D piece_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D piece_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D piece_orm : filter_linear_mipmap_anisotropic, repeat_disable;
// The colour the finish has in the scan. The piece's colour divided by this multiplies it.
uniform vec3 scan_color : source_color = vec3(0.81);
// 1: only strong colour is the finish (clay), so grey mortar on it keeps its own.
uniform float finish_is_saturated : hint_range(0.0, 1.0) = 0.0;
// How much darker than the scan a piece may be, each its own (old and new timber in one heap).
uniform float tone_spread : hint_range(0.0, 1.0) = 0.0;
// Share of the finish that has come off, in flakes and scuffs, down to `bare_color`. 0: none. What is left is faded unevenly.
uniform float finish_wear : hint_range(0.0, 1.0) = 0.0;
uniform vec3 bare_color : source_color = vec3(0.56, 0.54, 0.51);
uniform sampler2D piece_shapes : filter_nearest, repeat_disable;
uniform int piece_table_size = 0;
// Shadows come from the far version, shrunk to this so that it stays under the surface of the others.
uniform float shadow_size : hint_range(0.5, 1.0) = 0.94;

varying vec3 world_pos;
varying vec3 world_normal;
varying vec3 finish;
varying float finished;
varying float piece_random;
varying float depth;
varying float above_ground;

vec4 shape_texel(int index) {
	int width = textureSize(piece_shapes, 0).x;
	return texelFetch(piece_shapes, ivec2(index % width, index / width), 0);
}

void vertex() {
	vec4 piece = shape_texel(int(INSTANCE_CUSTOM.x + 0.5) * 3 + int(UV.y + 0.5));  // first corner, corners, length
	int corner = int(UV.x + 0.5);
	float finish_here = 0.0;
	if (corner < int(piece.y + 0.5)) {  // the rest stay at the middle: triangles without a size
		int width = textureSize(piece_shapes, 0).x;
		int at = (piece_table_size + width - 1) / width * width + (int(piece.x + 0.5) + corner) * 3;
		vec4 place = shape_texel(at);
		vec4 turn = shape_texel(at + 1);
		vec4 along = shape_texel(at + 2);
		VERTEX = place.xyz;
		finish_here = place.w;
		NORMAL = turn.xyz;
		float side = length(along.xyz) > 1.5 ? -1.0 : 1.0;
		TANGENT = normalize(along.xyz);
		BINORMAL = cross(NORMAL, TANGENT) * side;
		UV = vec2(turn.w, along.w);
	}
	if (IN_SHADOW_PASS) {
		VERTEX *= shadow_size;
	} else {
		mat4 whole = mat4(MODEL_MATRIX[0] * piece.z, MODEL_MATRIX[1] * piece.z, MODEL_MATRIX[2] * piece.z, MODEL_MATRIX[3]);
		VERTEX *= small_piece_scale(whole, VIEW_MATRIX, PROJECTION_MATRIX, VIEWPORT_SIZE);
	}
	world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	world_normal = normalize(mat3(MODEL_MATRIX) * NORMAL);
	piece_random = INSTANCE_CUSTOM.y;
	depth = INSTANCE_CUSTOM.z;
	above_ground = INSTANCE_CUSTOM.w + world_pos.y - MODEL_MATRIX[3].y;
	finished = finish_here;
	finish = to_linear(COLOR.rgb);
}

void fragment() {
	vec3 p = world_pos + piece_random * 17.0;
	float reach = widest_reach(world_pos);
	float broad = fbm_filtered(p * 6.0, reach * 6.0);
	float fine = fbm_filtered(p * 45.0, reach * 45.0);
	vec3 albedo = texture(piece_albedo, UV).rgb;
	vec3 orm = texture(piece_orm, UV).rgb;
	float high = max(albedo.r, max(albedo.g, albedo.b));
	float low = min(albedo.r, min(albedo.g, albedo.b));
	float strong = smoothstep(0.3, 0.6, (high - low) / max(high, 0.001));
	vec3 coat = finish;
	if (finish_wear > 0.0) {
		float patches = fbm_filtered(p * 5.0 + 9.0, reach * 5.0) + 0.45 * (fbm_filtered(p * 26.0, reach * 26.0) - 0.47);
		float left = smoothstep(-0.012, 0.012, patches - mix(0.2, 0.7, finish_wear));
		float faded = 0.55 * smoothstep(0.3, 0.6, fbm_filtered(p * 2.2 + 31.0, reach * 2.2));
		coat = mix(coat, vec3(dot(coat, vec3(0.2126, 0.7152, 0.0722))), faded) * (0.82 + 0.35 * fine);
		coat = mix(bare_color * (0.75 + 0.5 * fine), coat, left);
	}
	albedo *= mix(vec3(1.0), coat / max(scan_color, vec3(0.01)), finished * mix(1.0, strong, finish_is_saturated));
	albedo *= 1.0 - tone_spread * fract(piece_random * 7.31);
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
