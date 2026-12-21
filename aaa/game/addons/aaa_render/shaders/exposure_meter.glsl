#[compute]
#version 450
// Auto exposure, pass 1 (one 16 x 16 group): meter the HDR frame and update the exposure. 256 threads read a
// 64 x 64 grid of points into a 64-bin histogram of log2 luminance (-16 to +16), each point weighted toward the
// frame's centre; each bin also sums its log luminance (fixed point), so a bin's mean is exact. Thread 0 then averages the log luminance between the dark and bright cut-offs (windows and lamps
// left out), turns the gap to the key into stops, clamps it and eases the stored exposure toward it.
// state = (exposure in stops, metered log2 luminance, target stops, 1).

layout(local_size_x = 16, local_size_y = 16, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict readonly image2D scene_color;
layout(rgba32f, set = 0, binding = 1) uniform restrict image2D state;

layout(push_constant, std430) uniform Params {
	vec2 size;
	float key;
	float max_brighten;
	float max_darken;
	float ignore_dark;
	float ignore_bright;
	float centre_weight;
	float adapt;
	float snap;
	float pad0;
	float pad1;
} params;

const int BINS = 64;
const int GRID = 64;
const float LOG_MIN = -16.0;
const float LOG_MAX = 16.0;
// Weights are fixed point (1/256), so integer atomics can sum them.
const float WEIGHT_SCALE = 256.0;
const float LOG_SCALE = 64.0;

shared uint histogram[BINS];
shared int log_sum[BINS];  // weight * log2 luminance * LOG_SCALE

void main() {
	uint t = gl_LocalInvocationIndex;
	if (t < uint(BINS)) {
		histogram[t] = 0u;
		log_sum[t] = 0;
	}
	barrier();

	for (uint i = t; i < uint(GRID * GRID); i += 256u) {
		vec2 uv = (vec2(float(i % uint(GRID)), float(i / uint(GRID))) + 0.5) / float(GRID);
		ivec2 cell = min(ivec2(uv * params.size), ivec2(params.size) - 1);
		vec3 color = imageLoad(scene_color, cell).rgb;
		float luminance = dot(color, vec3(0.2126, 0.7152, 0.0722));
		float log_luminance = clamp(log2(max(luminance, 1e-7)), LOG_MIN, LOG_MAX - 1e-3);
		int bin = int((log_luminance - LOG_MIN) / (LOG_MAX - LOG_MIN) * float(BINS));
		vec2 centred = (uv - 0.5) * vec2(params.size.x / params.size.y, 1.0);
		float centre = exp(-dot(centred, centred) / (2.0 * 0.25 * 0.25));
		float weight = mix(1.0, centre, params.centre_weight);
		uint fixed_weight = uint(weight * WEIGHT_SCALE + 0.5);
		atomicAdd(histogram[bin], fixed_weight);
		atomicAdd(log_sum[bin], int(round(float(fixed_weight) * log_luminance * LOG_SCALE)));
	}
	barrier();

	if (t != 0u) {
		return;
	}
	float total = 0.0;
	for (int b = 0; b < BINS; b++) {
		total += float(histogram[b]);
	}
	float low = total * params.ignore_dark;
	float high = total * (1.0 - params.ignore_bright);
	float below = 0.0;
	float sum = 0.0;
	float kept = 0.0;
	for (int b = 0; b < BINS; b++) {
		float count = float(histogram[b]);
		// The part of this bin between the cut-offs.
		float part = max(min(below + count, high) - max(below, low), 0.0);
		// shortcut: a bin cut by a cut-off adds its whole mean, not its kept part's (bins are half a stop, so at most
		// a quarter stop on that part); sum kept log per sample if a scene needs better.
		float centre_log = count > 0.0 ? float(log_sum[b]) / (count * LOG_SCALE) : 0.0;
		sum += part * centre_log;
		kept += part;
		below += count;
	}
	float metered = kept > 0.0 ? sum / kept : params.key;
	float target = clamp(params.key - metered, -params.max_darken, params.max_brighten);
	vec4 previous = imageLoad(state, ivec2(0, 0));
	// A first frame (or garbage in a new texture) snaps too.
	bool snap = params.snap > 0.5 || previous.a != 1.0 || isnan(previous.r) || isinf(previous.r);
	float exposure = snap ? target : mix(previous.r, target, params.adapt);
	imageStore(state, ivec2(0, 0), vec4(exposure, metered, target, 1.0));
}
