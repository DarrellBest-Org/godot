#[compute]
#version 450
// Contact shadows, pass 2 (across, then down): evens out the noise of pass 1 without crossing an edge in depth.

#include "contact_shadows.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 1) uniform sampler2D source;
layout(rgba16f, set = 0, binding = 2) uniform restrict writeonly image2D result;

layout(push_constant, std430) uniform Params {
	ivec2 way;
	float radius;
	float pad;
} params;

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (pixel.x >= int(frame.size.x) || pixel.y >= int(frame.size.y)) {
		return;
	}
	vec4 here = texelFetch(source, pixel, 0);
	ivec2 last = ivec2(frame.size) - 1;
	int radius = int(ceil(params.radius));
	if (here.g <= 0.0 || radius <= 0) {
		imageStore(result, pixel, here);
		return;
	}
	// The surface's slope along this pass, from the flatter side, so a floor seen at a low angle still blurs.
	float before = texelFetch(source, clamp(pixel - params.way, ivec2(0), last), 0).g;
	float after = texelFetch(source, clamp(pixel + params.way, ivec2(0), last), 0).g;
	float slope = abs(after - here.g) < abs(here.g - before) ? after - here.g : here.g - before;
	float tolerance = max(here.g * 0.002, abs(slope) * 0.5);
	float total = 0.0;
	float weights = 0.0;
	for (int i = -radius; i <= radius; i++) {
		ivec2 there = pixel + params.way * i;
		if (any(lessThan(there, ivec2(0))) || any(greaterThan(there, last))) {
			continue;
		}
		vec2 tap = texelFetch(source, there, 0).rg;
		float off = abs(tap.g - (here.g + slope * float(i))) / tolerance;
		float share = float(i) / params.radius;
		float weight = exp(-2.0 * share * share) * exp(-off * off) * step(1e-6, tap.g);
		total += tap.r * weight;
		weights += weight;
	}
	imageStore(result, pixel, vec4(weights > 0.0 ? total / weights : here.r, here.gba));
}
