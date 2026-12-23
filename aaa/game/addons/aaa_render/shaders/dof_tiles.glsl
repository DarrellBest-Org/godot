#[compute]
#version 450
// Depth of field, passes 4 to 6: the largest near blur in each tile, then (across, then down) the largest that can
// reach each tile. Only in front of the focus does blur spill over what is sharp, so only the near layer needs this.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source; // the radii, then tiles
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D tiles;

layout(push_constant, std430) uniform Params {
	ivec2 source_size;
	ivec2 target_size;
	ivec2 axis; // 0, 0: shrink to tiles
	int tile;
	int spread; // tiles either way
	float reach; // the aperture's farthest corner, in blur radii
	float pad0;
	vec2 pad1;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, params.target_size))) {
		return;
	}
	float longest = 0.0;
	if (params.axis == ivec2(0)) {
		for (int y = 0; y < params.tile; y++) {
			for (int x = 0; x < params.tile; x++) {
				ivec2 at = min(cell * params.tile + ivec2(x, y), params.source_size - 1);
				vec4 radius = texelFetch(source, at, 0);
				if (radius.w > 0.0) {
					longest = max(longest, radius.y / radius.w * params.reach);
				}
			}
		}
	} else {
		for (int i = -params.spread; i <= params.spread; i++) {
			ivec2 at = cell + params.axis * i;
			if (any(lessThan(at, ivec2(0))) || any(greaterThanEqual(at, params.source_size))) {
				continue;
			}
			float radius = texelFetch(source, at, 0).x;
			if (radius > float((abs(i) - 1) * params.tile)) {
				longest = max(longest, radius);
			}
		}
	}
	imageStore(tiles, cell, vec4(longest, 0.0, 0.0, 0.0));
}
