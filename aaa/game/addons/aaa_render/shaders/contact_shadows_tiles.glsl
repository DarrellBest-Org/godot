#[versions]

single = "";
msaa = "#define MSAA";
single_count = "#define COUNT_WORK";
msaa_count = "#define MSAA\n#define COUNT_WORK";

#[compute]
#version 450
#VERSION_DEFINES
// Contact shadows, pass 1: for each tile of 8 x 8 pixels the plane that fits its depth best, and how far off it the
// worst pixel is. Depth is linear across the screen on any flat surface, so a tile of one is known by three numbers.

#include "contact_shadows.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in; // one tile each

layout(set = 0, binding = 1) uniform SCENE_SAMPLER scene_depth;
// x: depth in the tile's middle, yz: its change a pixel, w: the largest distance of a pixel's depth from that.
layout(set = 0, binding = 2, std430) restrict writeonly buffer Fits {
	vec4 fits[];
};

void main() {
	ivec2 tile = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(tile, frame.tiles)) || frame.cull == 0) {
		return;
	}
	ivec2 first = tile * TILE;
	ivec2 last = ivec2(frame.size) - 1;
	float depths[TILE * TILE];
#ifndef MSAA
	if (all(lessThanEqual(first + TILE - 1, last))) {
		// Four pixels a read.
		for (int y = 0; y < TILE; y += 2) {
			for (int x = 0; x < TILE; x += 2) {
				vec4 four = textureGather(scene_depth, (vec2(first + ivec2(x, y)) + 1.0) / frame.size);
				depths[y * TILE + x] = four.w;
				depths[y * TILE + x + 1] = four.z;
				depths[(y + 1) * TILE + x] = four.x;
				depths[(y + 1) * TILE + x + 1] = four.y;
			}
		}
		COUNT(WORK_TILE_READS, 16);
	} else
#endif
	{
		for (int i = 0; i < TILE * TILE; i++) {
			ivec2 pixel = first + ivec2(i % TILE, i / TILE);
			ivec2 inside = min(pixel, last);
			float depth = texelFetch(scene_depth, inside, 0).r;
			if (pixel != inside) {
				// Past the frame's edge a flat surface goes on as it was.
				depth = 2.0 * depth - texelFetch(scene_depth, max(2 * inside - pixel, ivec2(0)), 0).r;
			}
			depths[i] = depth;
		}
		COUNT(WORK_TILE_READS, TILE * TILE);
	}

	// Least squares on a regular grid: the mean, and the slopes over the sum of the squared offsets (64 * 5.25).
	vec3 fit = vec3(0.0);
	for (int i = 0; i < TILE * TILE; i++) {
		vec2 from_middle = vec2(i % TILE, i / TILE) - 3.5;
		fit += depths[i] * vec3(1.0 / 64.0, from_middle / 336.0);
	}
	float off = 0.0;
	for (int i = 0; i < TILE * TILE; i++) {
		vec2 from_middle = vec2(i % TILE, i / TILE) - 3.5;
		off = max(off, abs(depths[i] - fit.x - dot(fit.yz, from_middle)));
	}
	fits[tile_index(tile)] = vec4(fit, off);
}
