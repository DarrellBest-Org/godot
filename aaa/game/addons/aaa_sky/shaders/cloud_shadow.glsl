#[compute]
#version 450
// Share of the sun the clouds let through to each spot of sea level round the eye: finely for the ground, and over a
// far wider square for the shafts in the air.

// air.glslinc 24f96049c831
#include "air.glslinc"
// cloud_shape.glslinc 0acfd687b051
#include "cloud_shape.glslinc"
// air_map.glslinc d70b4d3aa913
#include "air_map.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1, r32f) uniform restrict writeonly image2D result;
// Through all clouds, and through the high altocumulus alone, for the air between the two layers.
layout(set = 0, binding = 2, rgba16f) uniform restrict writeonly image2D air;

// Direct light, plus what leaves the cloud still heading roughly along the sun's way.
float left_by(float depth) {
	return max(exp(-depth), 0.25 / (1.0 + 0.13 * depth) * (1.0 - exp(-depth)));
}

// The depth of the low clouds and of the altocumulus on the way from a spot of sea level to the lamp.
vec2 depth_over(vec2 place, int steps) {
	float mu = p.sun.y;
	vec2 depth = vec2(0.0);
	if (p.clouds.z > 0.0 && mu > 0.0) {
		float begin = to_shell(0.0, mu, p.clouds.x);
		float end = min(to_shell(0.0, mu, p.clouds.x + p.clouds.y), begin + 12.0);
		float dt = (end - begin) / float(steps);
		for (int i = 0; i < steps; i++) {
			float t = begin + (float(i) + 0.5) * dt;
			depth.x += cloud_at(place + p.sun.xz * t, height_at(0.0, mu, t), false) * dt;
		}
		depth.x *= p.clouds.w;
	}
	if (p.mid.y > 0.0 && mu > 0.0) {
		depth.y = mid_cloud(place + p.sun.xz * to_shell(0.0, mu, p.mid.x), 0.0) / max(mu, 0.15);
	}
	return depth;
}

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec2 aside = (vec2(at) + 0.5) / vec2(size) - 0.5;
	vec2 depth = depth_over(p.shadow.xy + aside * p.shadow.z, 40);
	imageStore(result, at, vec4(left_by(depth.x + depth.y)));
	depth = depth_over(p.shadow.xy + air_place(aside + 0.5, axis_of(p.sun.xyz)), 80);
	imageStore(air, at, vec4(left_by(depth.x + depth.y), left_by(depth.y), 0.0, 0.0));
}
