#[compute]
#version 450
// Film grade, pass 1: the frame's brightness sorted into a bilateral grid (Chen, Paris and Durand 2007): tiles across
// the frame, and in each tile BINS slabs by brightness, so bright and dark surfaces side by side never mix. The slabs
// lie side by side in one texture; one more slab holds the whole tile whatever its brightness.
// x = sum of brightness (stops from middle grey), y = weight.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict readonly image2D scene_color;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D grid;

layout(push_constant, std430) uniform Params {
	ivec2 size;
	ivec2 tiles;
	int tile_pixels;
	float middle_grey;
	vec2 pad;
} params;

#include "grade.glslinc"

void main() {
	ivec2 tile = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(tile, params.tiles))) {
		return;
	}
	vec2 bins[BINS];
	for (int i = 0; i < BINS; i++) {
		bins[i] = vec2(0.0);
	}
	vec2 whole = vec2(0.0);
	ivec2 first = tile * params.tile_pixels;
	ivec2 last = min(first + params.tile_pixels, params.size);
	int stride = max(params.tile_pixels / 16, 1); // up to 32 x 32 taps a tile
	for (int y = first.y; y < last.y; y += stride) {
		for (int x = first.x; x < last.x; x += stride) {
			float stops = stops_of(imageLoad(scene_color, ivec2(x, y)).rgb, params.middle_grey);
			// Split between the two nearest slabs, so the grid is smooth in brightness too.
			float slab = slab_of(stops);
			int low = clamp(int(floor(slab)), 0, BINS - 2);
			float share = clamp(slab - float(low), 0.0, 1.0);
			bins[low] += vec2(stops, 1.0) * (1.0 - share);
			bins[low + 1] += vec2(stops, 1.0) * share;
			whole += vec2(stops, 1.0);
		}
	}
	float scale = 1.0 / max(whole.y, 1.0);
	for (int i = 0; i < BINS; i++) {
		imageStore(grid, ivec2(tile.x + i * params.tiles.x, tile.y), vec4(bins[i] * scale, 0.0, 0.0));
	}
	imageStore(grid, ivec2(tile.x + BINS * params.tiles.x, tile.y), vec4(whole * scale, 0.0, 0.0));
}
