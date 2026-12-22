// The face rig (AaaFaceRig, head.rig): coarse triangles that every vertex of skin, mouth and hair follows. An expression
// moves and turns their corners; only the expressions in use are read.

const int RIG_WIDE = 4096;  // texels across, as in expressions.py
const int RIG_MOST = 16;    // as AaaFaceRig.MOST

/** Rig triangles: the indices of their three corners. */
uniform sampler2D rig_corners : filter_nearest, repeat_disable;
/** Corners at rest, in metres; in alpha how much of the neck's movement they follow. */
uniform sampler2D rig_rest : filter_nearest, repeat_disable;
/** For each expression a block of movements, then one of turns of the normal. */
uniform sampler2D rig_moves : filter_nearest, repeat_disable;
/** Rows of one block. */
uniform int rig_rows = 0;
/** Expressions in use, and for each its number and strength. */
uniform int rig_used = 0;
uniform vec2 rig_strength[RIG_MOST];
/** The neck's movement against the head since the rest pose, for a head on another body's neck. */
uniform bool rig_neck_moved = false;
uniform mat4 rig_neck = mat4(1.0);

ivec2 rig_texel(int index) {
	return ivec2(index % RIG_WIDE, index / RIG_WIDE);
}

ivec3 rig_triangle(int triangle) {
	return ivec3(texelFetch(rig_corners, rig_texel(triangle), 0).xyz + 0.5);
}

/** Movement of a corner and in w how much its skin folds, or with `block` 1 the turn of its normal. */
vec4 rig_move(int corner, int block) {
	ivec2 at = rig_texel(corner);
	vec4 sum = vec4(0.0);
	for (int i = 0; i < rig_used; i++) {
		int row = (int(rig_strength[i].x) * 2 + block) * rig_rows + at.y;
		sum += rig_strength[i].y * texelFetch(rig_moves, ivec2(at.x, row), 0);
	}
	return sum;
}

/** How far the neck takes a point that follows it by `share`. */
vec3 rig_bend(vec3 point, float share) {
	return rig_neck_moved ? share * ((rig_neck * vec4(point, 1.0)).xyz - point) : vec3(0.0);
}

/** Moves a mesh vertex that lies in a triangle with weights `second` and `third` for those corners. Returns how much
 *  the expression folds the skin there. */
float rig_mesh(float triangle, float second, float third, inout vec3 vertex, inout vec3 normal) {
	if (rig_used == 0 && !rig_neck_moved) {
		return 0.0;
	}
	ivec3 corner = rig_triangle(int(triangle + 0.5));
	vec3 share = vec3(1.0 - second - third, second, third);
	vec4 move = share.x * rig_move(corner.x, 0) + share.y * rig_move(corner.y, 0) + share.z * rig_move(corner.z, 0);
	vec4 turn = share.x * rig_move(corner.x, 1) + share.y * rig_move(corner.y, 1) + share.z * rig_move(corner.z, 1);
	vertex += move.xyz;
	normal = normalize(normal + turn.xyz);
	if (rig_neck_moved) {
		float follows = dot(share, vec3(texelFetch(rig_rest, rig_texel(corner.x), 0).w,
				texelFetch(rig_rest, rig_texel(corner.y), 0).w, texelFetch(rig_rest, rig_texel(corner.z), 0).w));
		vertex += rig_bend(vertex, follows);
		normal = normalize(mix(normal, mat3(rig_neck) * normal, follows));
	}
	return move.w;
}

/** The turn of a triangle whose edges from its first corner are `b` and `c`. */
mat3 rig_frame(vec3 b, vec3 c) {
	vec3 along = normalize(b);
	vec3 up = normalize(cross(b, c));
	return mat3(along, up, cross(along, up));
}

/** Carries a point of a strand, its direction and the skin's normal with the triangle its root stands on. The root
 *  stretches with the skin; the strand, `offset` from root to point, only turns. */
void rig_strand(float triangle, vec3 offset, inout vec3 point, inout vec3 along, inout vec3 normal) {
	if (rig_used == 0 && !rig_neck_moved) {
		return;
	}
	ivec3 corner = rig_triangle(int(triangle + 0.5));
	vec4 rest_a = texelFetch(rig_rest, rig_texel(corner.x), 0);
	vec4 rest_b = texelFetch(rig_rest, rig_texel(corner.y), 0);
	vec4 rest_c = texelFetch(rig_rest, rig_texel(corner.z), 0);
	vec3 a = rest_a.xyz;
	vec3 b = rest_b.xyz - a;
	vec3 c = rest_c.xyz - a;
	vec3 moved_a = a + rig_move(corner.x, 0).xyz;
	vec3 moved_b = rest_b.xyz + rig_move(corner.y, 0).xyz;
	vec3 moved_c = rest_c.xyz + rig_move(corner.z, 0).xyz;
	moved_a += rig_bend(moved_a, rest_a.w);
	moved_b += rig_bend(moved_b, rest_b.w) - moved_a;
	moved_c += rig_bend(moved_c, rest_c.w) - moved_a;
	mat3 stretch = mat3(moved_b, moved_c, normalize(cross(moved_b, moved_c))) * inverse(mat3(b, c, normalize(cross(b, c))));
	mat3 turn = rig_frame(moved_b, moved_c) * transpose(rig_frame(b, c));
	point = moved_a + stretch * (point - offset - a) + turn * offset;
	along = turn * along;
	normal = turn * normal;
}
