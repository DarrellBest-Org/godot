#[compute]
#version 450
// The cloud shadow that the ground sees: from the map before into the newest one, so that a new one never jumps in.

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D before;
layout(set = 0, binding = 2) uniform sampler2D newest;
layout(set = 0, binding = 3, r32f) uniform restrict writeonly image2D result;

layout(push_constant, std430) uniform Push {
	vec2 offset; // from a place on the newest map to the same place on the one before, in maps
	float share; // of the newest
	float pad;
}
push;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	vec2 uv = (vec2(at) + 0.5) / vec2(imageSize(result));
	float old = textureLod(before, uv + push.offset, 0.0).r;
	imageStore(result, at, vec4(mix(old, textureLod(newest, uv, 0.0).r, push.share)));
}
