#[compute]
#version 450
// The tiling noise clouds are carved from, made once: 0 the billowing shape (Perlin-Worley, Schneider 2015),
// 1 the fine detail that frays its edges, 2 the weather (where clouds stand and how tall, in two slices).

layout(local_size_x = 4, local_size_y = 4, local_size_z = 4) in;
layout(set = 0, binding = 0, rgba16f) uniform restrict writeonly image3D result;
layout(push_constant, std430) uniform Push {
	int kind;
	int slice;
	int pad_a;
	int pad_b;
}
push;

uvec3 pcg(uvec3 v) {
	v = v * 1664525u + 1013904223u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	v ^= v >> 16u;
	v.x += v.y * v.z;
	v.y += v.z * v.x;
	v.z += v.x * v.y;
	return v;
}

vec3 random(ivec3 cell, int period, uint seed) {
	// Neighbours to the left of the first cell have negative coordinates. GLSL leaves % on
	// negative integers undefined. Shift by a whole period before taking the unsigned remainder.
	uvec3 wrapped = uvec3(cell + period) % uint(period);
	return vec3(pcg(wrapped + uvec3(seed, seed * 7u, seed * 13u))) / 4294967295.0;
}

float worley(vec3 at, int period, uint seed) {
	at *= float(period);
	ivec3 cell = ivec3(floor(at));
	float nearest = 1.0;
	for (int z = -1; z <= 1; z++) {
		for (int y = -1; y <= 1; y++) {
			for (int x = -1; x <= 1; x++) {
				ivec3 other = cell + ivec3(x, y, z);
				vec3 away = vec3(other) + random(other, period, seed) - at;
				nearest = min(nearest, dot(away, away));
			}
		}
	}
	return 1.0 - sqrt(nearest);
}

float perlin(vec3 at, int period, uint seed) {
	at *= float(period);
	ivec3 cell = ivec3(floor(at));
	vec3 f = at - vec3(cell);
	vec3 s = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
	float corners[8];
	for (int i = 0; i < 8; i++) {
		ivec3 step_to = ivec3(i & 1, (i >> 1) & 1, i >> 2);
		vec3 slope = normalize(random(cell + step_to, period, seed) * 2.0 - 1.0 + 1e-4);
		corners[i] = dot(slope, f - vec3(step_to));
	}
	vec4 x = mix(vec4(corners[0], corners[2], corners[4], corners[6]),
			vec4(corners[1], corners[3], corners[5], corners[7]), s.x);
	vec2 y = mix(x.xz, x.yw, s.y);
	return mix(y.x, y.y, s.z);
}

float perlin_sum(vec3 at, int period, int octaves, uint seed) {
	float sum = 0.0;
	float weight = 1.0;
	float total = 0.0;
	for (int i = 0; i < octaves; i++) {
		sum += perlin(at, period, seed + uint(i)) * weight;
		total += weight;
		weight *= 0.5;
		period *= 2;
	}
	return clamp(sum / total * 1.1 + 0.5, 0.0, 1.0);
}

float worley_sum(vec3 at, int period, uint seed) {
	return clamp(worley(at, period, seed) * 0.625 + worley(at, period * 2, seed + 1u) * 0.25 +
			worley(at, period * 4, seed + 2u) * 0.125, 0.0, 1.0);
}

// Where single clouds stand: rounded hills on a jittered grid, each its own height and width, so a cut through them
// leaves a few whole clouds of different sizes. Close neighbours melt into one.
float cells(vec2 at, int period, uint seed) {
	at *= float(period);
	ivec2 cell = ivec2(floor(at));
	float together = 0.0;
	for (int y = -2; y <= 2; y++) {
		for (int x = -2; x <= 2; x++) {
			ivec3 other = ivec3(cell + ivec2(x, y), 0);
			vec3 place = random(other, period, seed);
			vec3 build = random(other, period, seed + 1u);
			vec2 away = vec2(other.xy) + place.xy - at;
			float turn = build.y * 6.2831853;
			away = vec2(away.x * cos(turn) + away.y * sin(turn), (away.y * cos(turn) - away.x * sin(turn)) * 1.5);
			float peak = 0.25 + 0.75 * place.z;
			float hill = peak - dot(away, away) / mix(0.8, 1.8, build.x);
			together += exp(12.0 * hill);
		}
	}
	return log(together + 1.0) / 12.0;
}

float remap(float v, float a, float b, float c, float d) {
	return c + clamp((v - a) / (b - a), 0.0, 1.0) * (d - c);
}

void main() {
	ivec3 at = ivec3(gl_GlobalInvocationID) + ivec3(0, 0, push.slice);
	ivec3 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec3 uvw = (vec3(at) + 0.5) / vec3(size);
	vec4 value = vec4(0.0);
	if (push.kind == 0) {
		float billows = worley_sum(uvw, 5, 11u);
		value.x = remap(perlin_sum(uvw, 4, 6, 3u), 0.0, 1.0, billows, 1.0);
		value.y = worley_sum(uvw, 10, 23u);
	} else if (push.kind == 1) {
		value.x = worley_sum(uvw, 4, 41u);
		value.y = perlin_sum(uvw, 4, 4, 47u);
	} else {
		uvw.z = 0.37;
		float gather = remap(perlin_sum(uvw, 4, 5, 61u), 0.2, 0.8, 0.0, 1.0);
		vec2 bend = vec2(perlin_sum(uvw, 16, 3, 71u), perlin_sum(uvw, 16, 3, 77u)) - 0.5;
		float hill = clamp(cells(uvw.xy + bend * 0.07, 8, 101u), 0.0, 1.0);
		if (at.z == 0) {
			value.x = gather;
			value.y = hill;
			value.z = perlin_sum(uvw, 5, 7, 83u); // cirrus
			value.w = perlin_sum(uvw, 3, 3, 97u); // cirrus streaks bend by this
		} else {
			// Fair weather leaves smaller clouds in groups between the large ones. Make the two sizes
			// here once so every ray, including a shadow ray, can read both in the same filtered sample.
			float little = cells(uvw.xy + bend * 0.023, 25, 149u);
			little -= 0.25 * (1.0 - smoothstep(0.35, 0.65, gather));
			float large = hill - 0.12;
			float blend = max(0.08 - abs(large - little), 0.0);
			value.x = hill;
			value.y = max(large, little) + blend * blend * 3.0;
			value.z = smoothstep(-0.05, 0.18, little - large); // which size shapes the top
			value.w = gather;
		}
	}
	imageStore(result, at, value);
}
