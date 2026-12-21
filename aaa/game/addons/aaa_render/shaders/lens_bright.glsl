#[compute]
#version 450
// Lens, pass 1: the light that throws anamorphic streaks. Averages each 2 x 2 block of the HDR frame into half
// resolution and keeps only what is brighter than the threshold (soft knee: the part above it, in the pixel's
// own colour), so a lamp streaks and a lit wall does not. What passes is capped, so a glint does not streak the frame.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict readonly image2D scene_color;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D bright;

layout(push_constant, std430) uniform Params {
	vec2 size;
	vec2 half_size;
	float threshold;
	float cap;
	float pad1;
	float pad2;
} params;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.half_size.x) || cell.y >= int(params.half_size.y)) {
		return;
	}
	ivec2 last = ivec2(params.size) - 1;
	ivec2 base = cell * 2;
	vec3 sum = vec3(0.0);
	for (int y = 0; y < 2; y++) {
		for (int x = 0; x < 2; x++) {
			vec3 texel = imageLoad(scene_color, min(base + ivec2(x, y), last)).rgb;
			// A NaN or infinite pixel (a bad HDR value) would streak across the frame (inf * 0 is NaN below): it adds nothing.
			if (any(isnan(texel)) || any(isinf(texel))) {
				texel = vec3(0.0);
			}
			sum += texel;
		}
	}
	vec3 color = sum * 0.25;
	float luminance = dot(color, vec3(0.2126, 0.7152, 0.0722));
	float above = min(max(luminance - params.threshold, 0.0), params.cap);
	vec3 result = luminance > 0.0 ? color * (above / luminance) : vec3(0.0);
	imageStore(bright, cell, vec4(result, 1.0));
}
