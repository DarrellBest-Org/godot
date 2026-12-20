#[compute]
#version 450
// Sun shafts, pass 2: a radial blur toward the sun's place on screen (Mitchell, GPU Gems 3 ch. 13). Run twice,
// the second time with a step 1/samples as long, so the shafts get samples^2 taps without banding.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D source;
layout(rgba16f, set = 0, binding = 1) uniform restrict writeonly image2D target;

layout(push_constant, std430) uniform Params {
	vec2 sun_uv;
	vec2 size;
	float density;
	float decay;
	float samples;
	float jitter_seed;
} params;

float hash(vec2 p) {
	return fract(sin(dot(p, vec2(12.9898, 78.233)) + params.jitter_seed) * 43758.5453);
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.size;
	int count = int(params.samples);
	vec2 step_uv = (params.sun_uv - uv) * params.density / float(count);
	vec2 at = uv + step_uv * hash(vec2(cell));
	vec3 sum = vec3(0.0);
	float weight = 1.0;
	float total = 0.0;
	for (int i = 0; i < count; i++) {
		sum += textureLod(source, at, 0.0).rgb * weight;
		total += weight;
		weight *= params.decay;
		at += step_uv;
	}
	imageStore(target, cell, vec4(sum / max(total, 1e-4), 1.0));
}
