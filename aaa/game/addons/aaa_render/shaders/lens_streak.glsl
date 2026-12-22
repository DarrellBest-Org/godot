#[compute]
#version 450
// Lens, pass 2 (run three times, strides 1, 8 and 64 for streaks; 1, 4 and 16 each way for halation): blur the bright light along `dir`. 8 taps each side of
// the pixel, `stride` pixels apart, weighted by exp(-distance * falloff) and normalised; three passes in a row
// spread a point into a thin line with a smooth exponential tail hundreds of pixels long.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D target;

layout(push_constant, std430) uniform Params {
	vec2 half_size;
	float stride;
	float falloff;
	vec2 dir;  // (1, 0) blurs sideways (streaks), (0, 1) up and down (halation uses both)
	vec2 pad;
} params;

const int TAPS = 8;

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.half_size.x) || cell.y >= int(params.half_size.y)) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.half_size;
	vec2 step_uv = params.dir * params.stride / params.half_size;
	vec3 sum = vec3(0.0);
	float weights = 0.0;
	for (int i = -TAPS; i <= TAPS; i++) {
		float weight = exp(-abs(float(i)) * params.stride * params.falloff);
		vec2 at = uv + float(i) * step_uv;
		// Past the frame's edge counts as dark (no light comes in from outside the picture).
		if (all(greaterThanEqual(at, vec2(0.0))) && all(lessThanEqual(at, vec2(1.0)))) {
			sum += textureLod(source, at, 0.0).rgb * weight;
		}
		weights += weight;
	}
	imageStore(target, cell, vec4(sum / weights, 1.0));
}
