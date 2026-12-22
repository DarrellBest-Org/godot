#[compute]
#version 450
// The cloud shadows that ground and air see: from the maps before into the newest ones, so that new ones never jump in.

// air_map.glslinc d70b4d3aa913
#include "air_map.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D before;
layout(set = 0, binding = 2) uniform sampler2D newest;
layout(set = 0, binding = 3, r32f) uniform restrict writeonly image2D result;
layout(set = 0, binding = 4) uniform sampler2D air_before;
layout(set = 0, binding = 5) uniform sampler2D air_newest;
layout(set = 0, binding = 6, rgba16f) uniform restrict writeonly image2D air;

layout(push_constant, std430) uniform Push {
	vec2 offset; // from a place on the newest map to the same place on the one before, in km
	float side; // of the ground's map, in km
	float share; // of the newest
	vec4 axes; // of the air's newest map and of the one before
}
push;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	vec2 uv = (vec2(at) + 0.5) / vec2(imageSize(result));
	float old = textureLod(before, uv + push.offset / push.side, 0.0).r;
	imageStore(result, at, vec4(mix(old, textureLod(newest, uv, 0.0).r, push.share)));
	vec4 old_air = textureLod(air_before, air_uv(air_place(uv, push.axes.xy) + push.offset, push.axes.zw), 0.0);
	imageStore(air, at, mix(old_air, textureLod(air_newest, uv, 0.0), push.share));
}
