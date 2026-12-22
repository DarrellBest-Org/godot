#[compute]
#version 450
// Motion blur, pass 4: the longest smear that can reach each tile, from the tile and the eight round it. A smear is
// never longer than a tile. A corner tile counts only if its smear slopes towards this one (Guertin et al. 2014).

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D tiles;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D neighbours;

layout(push_constant, std430) uniform Params {
	ivec2 tile_count;
	ivec2 pad;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, params.tile_count))) {
		return;
	}
	vec2 longest = vec2(0.0);
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			ivec2 at = cell + ivec2(x, y);
			if (any(lessThan(at, ivec2(0))) || any(greaterThanEqual(at, params.tile_count))) {
				continue;
			}
			vec2 travel = texelFetch(tiles, at, 0).xy;
			if (travel.x * travel.y * float(x * y) < 0.0) {
				continue;
			}
			if (dot(travel, travel) > dot(longest, longest)) {
				longest = travel;
			}
		}
	}
	imageStore(neighbours, cell, vec4(longest, 0.0, 0.0));
}
