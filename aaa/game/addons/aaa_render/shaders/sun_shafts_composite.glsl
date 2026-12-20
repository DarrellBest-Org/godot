#[compute]
#version 450
// Sun shafts, pass 3: add the blurred shafts to the scene as light, before tonemapping.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D scene_color;
layout(set = 0, binding = 1) uniform sampler2D shafts;

layout(push_constant, std430) uniform Params {
	vec4 tint;
	vec2 size;
	float intensity;
	float pad;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.size;
	vec4 color = imageLoad(scene_color, cell);
	color.rgb += textureLod(shafts, uv, 0.0).rgb * params.tint.rgb * params.intensity;
	imageStore(scene_color, cell, color);
}
