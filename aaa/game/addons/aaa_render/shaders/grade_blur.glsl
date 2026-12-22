#[compute]
#version 450
// Film grade, pass 2: blurs the grid along one axis (across, down, then between brightness slabs).

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D target;

layout(push_constant, std430) uniform Params {
	ivec2 tiles;
	int axis; // 0 across, 1 down, 2 slabs
	int pad;
} params;

#include "grade.glslinc"

const float WEIGHTS[3] = float[3](0.375, 0.25, 0.0625);

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= params.tiles.x * (BINS + 1) || cell.y >= params.tiles.y) {
		return;
	}
	int slab = cell.x / params.tiles.x;
	ivec2 tile = ivec2(cell.x - slab * params.tiles.x, cell.y);
	vec2 sum = vec2(0.0);
	for (int i = -2; i <= 2; i++) {
		ivec2 at = tile;
		int in_slab = slab;
		if (params.axis == 0) {
			at.x = clamp(tile.x + i, 0, params.tiles.x - 1);
		} else if (params.axis == 1) {
			at.y = clamp(tile.y + i, 0, params.tiles.y - 1);
		} else if (slab < BINS) { // the whole-tile slab has no neighbours in brightness
			in_slab = slab + i;
			if (in_slab < 0 || in_slab >= BINS) {
				continue;
			}
		}
		sum += texelFetch(source, ivec2(at.x + in_slab * params.tiles.x, at.y), 0).xy * WEIGHTS[abs(i)];
	}
	imageStore(target, cell, vec4(sum, 0.0, 0.0));
}
