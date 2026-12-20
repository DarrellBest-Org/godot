#[compute]
#version 450
// Lens, pass 4: write the frame back with chromatic aberration (red read from a slightly bigger image, blue from a
// slightly smaller one, both about the centre), the streaks added as light, and film grain: a seeded noise
// multiplying the pixel by 2^(grain * n), so it is the same strength in stops at any brightness. Effects at 0 are
// skipped, not multiplied by 0 (the unused textures may hold anything, NaN included).

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D scene_color;
layout(set = 0, binding = 1) uniform sampler2D copy;
layout(set = 0, binding = 2) uniform sampler2D streaks;

layout(push_constant, std430) uniform Params {
	vec4 streak;  // rgb tint, a = intensity
	vec2 size;
	float aberration;
	float grain;
	float grain_size;
	float seed;
	float frame;
	float pad;
} params;

// PCG hash (Jarzynski and Olano, "Hash Functions for GPU Rendering", 2020): good noise from integers.
uint pcg(uint v) {
	uint state = v * 747796405u + 2891336453u;
	uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
	return (word >> 22u) ^ word;
}

float uniform01(uint v) {
	return float(pcg(v)) / 4294967295.0;
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.size.x) || cell.y >= int(params.size.y)) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.size;
	vec4 color = imageLoad(scene_color, cell);

	if (params.aberration > 0.0) {
		// Scale grows with distance from the centre: (uv - 0.5) * (1 + k) puts the red image k bigger at the edge.
		vec2 centred = uv - 0.5;
		color.r = textureLod(copy, 0.5 + centred * (1.0 - params.aberration), 0.0).r;
		color.b = textureLod(copy, 0.5 + centred * (1.0 + params.aberration), 0.0).b;
	}
	if (params.streak.a > 0.0) {
		color.rgb += textureLod(streaks, uv, 0.0).rgb * params.streak.rgb * params.streak.a;
	}
	if (params.grain > 0.0) {
		uvec2 grain_cell = uvec2(vec2(cell) / params.grain_size);
		uint key = pcg(grain_cell.x + pcg(grain_cell.y + pcg(uint(int(params.seed)) + pcg(uint(params.frame)))));
		// Sum of two uniforms: a triangular distribution, mean 0, close enough to film grain's bell shape.
		float n = uniform01(key) + uniform01(key ^ 0x9e3779b9u) - 1.0;
		color.rgb *= exp2(params.grain * n);
	}
	imageStore(scene_color, cell, color);
}
