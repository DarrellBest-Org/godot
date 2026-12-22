#[compute]
#version 450
// Share of the sun the clouds let through to each spot of sea level round the eye.

// air.glslinc b2539786b3dd
#include "air.glslinc"
// cloud_shape.glslinc 4e127f7f4aa7
#include "cloud_shape.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1, r32f) uniform restrict writeonly image2D result;

const int STEPS = 40;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec2 place = p.shadow.xy + ((vec2(at) + 0.5) / vec2(size) - 0.5) * p.shadow.z;
	float mu = p.sun.y;
	float amount = 0.0;
	if (p.clouds.z > 0.0 && mu > 0.0) {
		float begin = to_shell(0.0, mu, p.clouds.x);
		float end = min(to_shell(0.0, mu, p.clouds.x + p.clouds.y), begin + 12.0);
		float dt = (end - begin) / float(STEPS);
		for (int i = 0; i < STEPS; i++) {
			float t = begin + (float(i) + 0.5) * dt;
			amount += cloud_at(place + p.sun.xz * t, height_at(0.0, mu, t), false) * dt;
		}
	}
	// Direct light, plus what leaves the cloud still heading roughly along the sun's way.
	float depth = amount * p.clouds.w;
	imageStore(result, at, vec4(max(exp(-depth), 0.25 / (1.0 + 0.13 * depth) * (1.0 - exp(-depth)))));
}
