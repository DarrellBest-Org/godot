#[compute]
#version 450
// Depth of field, pass 3 (once per level): halves the four layers. They are premultiplied, so a plain average is right.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D from_far;
layout(set = 0, binding = 1) uniform sampler2D from_near;
layout(set = 0, binding = 2) uniform sampler2D from_focus;
layout(set = 0, binding = 3) uniform sampler2D from_radii;
layout(rgba16f, set = 0, binding = 4) uniform restrict writeonly image2D to_far;
layout(rgba16f, set = 0, binding = 5) uniform restrict writeonly image2D to_near;
layout(rgba16f, set = 0, binding = 6) uniform restrict writeonly image2D to_focus;
layout(rgba16f, set = 0, binding = 7) uniform restrict writeonly image2D to_radii;

layout(push_constant, std430) uniform Params {
	ivec2 target_size;
	ivec2 pad;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, params.target_size))) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / vec2(params.target_size); // linear filter: four texels at once
	imageStore(to_far, cell, textureLod(from_far, uv, 0.0));
	imageStore(to_near, cell, textureLod(from_near, uv, 0.0));
	imageStore(to_focus, cell, textureLod(from_focus, uv, 0.0));
	imageStore(to_radii, cell, textureLod(from_radii, uv, 0.0));
}
