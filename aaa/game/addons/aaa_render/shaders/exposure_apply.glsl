#[compute]
#version 450
// Auto exposure, pass 2: scale the HDR frame by 2^exposure (stops, from the meter pass), before tonemapping.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D scene_color;
layout(rgba32f, set = 0, binding = 1) uniform restrict readonly image2D state;

layout(push_constant, std430) uniform Params {
	vec2 size;
	vec2 pad;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	float exposure = imageLoad(state, ivec2(0, 0)).r;
	vec4 color = imageLoad(scene_color, cell);
	color.rgb *= exp2(exposure);
	imageStore(scene_color, cell, color);
}
