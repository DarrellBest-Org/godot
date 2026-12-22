#[compute]
#version 450
// Motion blur, passes 2 and 3: the longest smear in each tile, one axis at a time (a row of tile_pixels, then a column
// of those).

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D tiles;

layout(push_constant, std430) uniform Params {
	ivec2 source_size;
	ivec2 target_size;
	ivec2 step; // tile_pixels along the axis this pass shrinks, 1 along the other
	ivec2 axis;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, params.target_size))) {
		return;
	}
	ivec2 first = cell * params.step;
	int count = max(params.step.x, params.step.y);
	vec2 longest = vec2(0.0);
	for (int i = 0; i < count; i++) {
		ivec2 at = first + params.axis * i;
		if (any(greaterThanEqual(at, params.source_size))) {
			break;
		}
		vec2 travel = texelFetch(source, at, 0).xy;
		if (dot(travel, travel) > dot(longest, longest)) {
			longest = travel;
		}
	}
	imageStore(tiles, cell, vec4(longest, 0.0, 0.0));
}
