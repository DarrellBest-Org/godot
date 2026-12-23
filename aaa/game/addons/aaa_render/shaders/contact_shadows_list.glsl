#[versions]

plain = "";
count = "#define COUNT_WORK";

#[compute]
#version 450
#VERSION_DEFINES
// Contact shadows, pass 3: lists the marked tiles and those round them (the later passes read across a tile's edge), and
// counts them into the arguments of the indirect dispatches after this.

#include "contact_shadows.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in; // one tile each

layout(set = 0, binding = 3, std430) restrict readonly buffer Marks {
	uint marks[];
};
layout(set = 0, binding = 4, std430) restrict buffer List {
	uint listed; // how many
	uint list[]; // tile indices
};
layout(set = 0, binding = 5, std430) restrict buffer Groups {
	uint each[3]; // one group a tile
	uint four[3]; // one group for four tiles, at half resolution
} groups;

void main() {
	ivec2 tile = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(tile, frame.tiles))) {
		return;
	}
	bool wanted = frame.debug > 0.5; // the mask is shown over the whole frame
	ivec2 low = max(tile - frame.ring, ivec2(0));
	ivec2 high = min(tile + frame.ring, frame.tiles - 1);
	for (int y = low.y; y <= high.y && !wanted; y++) {
		for (int x = low.x; x <= high.x && !wanted; x++) {
			wanted = marks[tile_index(ivec2(x, y))] != 0u;
			COUNT(WORK_TILE_READS, 1);
		}
	}
	if (!wanted) {
		return;
	}
	COUNT(WORK_TILES, 1);
	uint place = atomicAdd(listed, 1u);
	atomicAdd(groups.each[0], 1u);
	list[place] = uint(tile_index(tile));
	if (place % 4u == 0u) {
		atomicAdd(groups.four[0], 1u);
	}
}
