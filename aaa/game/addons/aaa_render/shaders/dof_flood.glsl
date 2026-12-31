#[compute]
#version 450
// Depth of field, pass 8 (once per jump, each half the last): for every cell a near object hides, the nearest cell that
// shows what is behind it. Jump flooding: a cell takes the best answer among itself and its eight neighbours one jump
// away. Cells that are visible keep themselves and read nothing more.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source;
// Offset to the nearest visible cell known so far (x, y), 1 where there is one (z)
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D target;

layout(push_constant, std430) uniform Params {
	ivec2 size;
	int jump;
	int pad;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, params.size))) {
		return;
	}
	vec4 nearest = texelFetch(source, cell, 0);
	float shortest = nearest.z > 0.0 ? dot(nearest.xy, nearest.xy) : 1e9;
	if (shortest > 0.0) {
		for (int i = 0; i < 9; i++) {
			ivec2 to = (ivec2(i % 3, i / 3) - 1) * params.jump;
			ivec2 at = cell + to;
			if (i == 4 || any(lessThan(at, ivec2(0))) || any(greaterThanEqual(at, params.size))) {
				continue;
			}
			vec4 found = texelFetch(source, at, 0);
			vec2 offset = found.xy + vec2(to);
			float far = dot(offset, offset);
			if (found.z > 0.0 && far < shortest) {
				shortest = far;
				nearest = vec4(offset, 1.0, 0.0);
			}
		}
	}
	imageStore(target, cell, nearest);
}
