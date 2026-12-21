#[compute]
#version 450
// Lens, pass 3 (only with chromatic aberration): copy the frame, so the composite can read neighbouring pixels of
// the picture while it rewrites it.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict readonly image2D scene_color;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D copy;

layout(push_constant, std430) uniform Params {
	vec2 size;
	vec2 pad;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	imageStore(copy, cell, imageLoad(scene_color, cell));
}
