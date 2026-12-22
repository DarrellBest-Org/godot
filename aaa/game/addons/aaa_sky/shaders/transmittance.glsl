#[compute]
#version 450
// Share of the sun that reaches a height through the air, over (sun height, height above ground).

// air.glslinc b2539786b3dd
#include "air.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1, rgba32f) uniform restrict writeonly image2D result;

const int STEPS = 96;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec2 unit = vec2(at) / vec2(size - 1);
	float s = unit.x * 2.0 - 1.0;
	float mu = sign(s) * s * s;
	float height = max(unit.y * unit.y * (TOP - GROUND), 1e-3);
	float end = to_shell(height, mu, TOP - GROUND);
	vec3 depth = vec3(0.0);
	for (int i = 0; i < STEPS; i++) {
		float a = float(i) / float(STEPS);
		float b = float(i + 1) / float(STEPS);
		a *= a;
		b *= b;
		depth += density_at(max(height_at(height, mu, end * 0.5 * (a + b)), 0.0)) * end * (b - a);
	}
	imageStore(result, at, exp(-loss_at(depth)));
}
