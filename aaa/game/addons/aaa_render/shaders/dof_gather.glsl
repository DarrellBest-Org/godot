#[compute]
#version 450
// Depth of field, pass 7: scatter as gather. A real lens spreads each point over the aperture's shape, scaled by its
// blur; here each pixel collects the points whose shape reaches it, each divided by the area it was spread over, so
// a small bright light keeps its energy as a disc. Taps lie on rings (1, 6, 12, 18...), and each reads the level of
// the shrunken layers that covers the gap to the next, so a light between taps is not missed and nothing is noisy.
//
// Behind the focus: a pixel collects no wider than its own blur (what is farther only shows where the pixel's own
// surface ends) and only from what is also behind the focus, so an object in focus never bleeds into it.
// In front: the collected coverage is an opacity, 0.5 at a blurred object's edge, laid over the rest. What such an
// object hides near its edge shows through in a real lens, but was never drawn: its surroundings stand in ("fill").

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

// Linear filter, all levels
layout(set = 0, binding = 0) uniform sampler2D far_layer;
layout(set = 0, binding = 1) uniform sampler2D near_layer;
layout(set = 0, binding = 2) uniform sampler2D focus_layer;
layout(set = 0, binding = 3) uniform sampler2D radii;
layout(set = 0, binding = 4) uniform sampler2D tiles;
layout(std430, set = 0, binding = 5) restrict readonly buffer Kernel {
	vec4 taps[]; // direction, ring, the aperture's radius that way
} kernel;
layout(rgba16f, set = 0, binding = 6) uniform restrict writeonly image2D far_blur; // colour, 1 where valid
layout(rgba16f, set = 0, binding = 7) uniform restrict writeonly image2D near_blur; // premultiplied, opacity
layout(rgba16f, set = 0, binding = 8) uniform restrict writeonly image2D near_fill; // colour, 1 where valid

layout(push_constant, std430) uniform Params {
	vec2 half_size;
	int tile;
	int rings;
	float cat_eye;
	float max_level;
	vec2 pad;
} params;

const int MAX_RINGS = 8;
const float SHARP = 0.25; // half-resolution pixels: a smaller blur is not in the layers

vec2 squeeze; // half the distance between the two rims that clip the aperture here
float before[MAX_RINGS + 2]; // weight of all rings inside ring i
float ring[MAX_RINGS + 1];

int taps_of(int rings) {
	return 1 + 3 * rings * (rings + 1);
}

// The aperture's radius towards a tap. Off the frame's centre the lens's front and rear rims each hide a part of it
// (optical vignetting), leaving the overlap of two discs: a cat's eye.
float aperture(vec4 tap) {
	if (params.cat_eye <= 0.0) {
		return tap.w;
	}
	float along = dot(tap.xy, squeeze);
	return min(tap.w, sqrt(along * along + 1.0 - dot(squeeze, squeeze)) - abs(along));
}

// Adds up each ring's share of the aperture, for spread_over().
void measure_rings(int rings) {
	for (int i = 0; i <= MAX_RINGS; i++) {
		ring[i] = 0.0;
	}
	for (int i = 0; i < taps_of(rings); i++) {
		float a = aperture(kernel.taps[i]);
		ring[int(kernel.taps[i].z)] += a * a;
	}
	before[0] = 0.0;
	for (int i = 0; i <= MAX_RINGS; i++) {
		before[i + 1] = before[i] + ring[i];
	}
}

// Whether a point blurred over `reach` rings covers a tap on ring `at`: soft over one ring.
float covers(float reach, float at) {
	return clamp(reach - at + 0.5, 0.0, 1.0);
}

// The sum of covers() over all taps: what a point's light is divided by. Exact, so an even surface comes out even.
float spread_over(float reach, int rings) {
	float edge = min(reach + 0.5, float(rings + 1));
	int whole = int(edge);
	return before[whole] + (whole <= rings ? ring[whole] * (edge - float(whole)) : 0.0);
}

float level_of(float spacing) {
	return clamp(log2(max(spacing, 1.0)) - 0.5, 0.0, params.max_level);
}

vec4 gather_far(vec2 uv, float own) {
	int rings = clamp(int(ceil(own)), 1, params.rings);
	float spacing = own / float(rings);
	float level = level_of(spacing);
	measure_rings(rings);
	vec4 sum = vec4(0.0);
	for (int i = 0; i < taps_of(rings); i++) {
		vec4 tap = kernel.taps[i];
		float a = aperture(tap);
		vec2 at = uv + tap.xy * (a * tap.z * spacing) / params.half_size;
		vec4 behind = textureLod(far_layer, at, level);
		if (behind.a <= 1e-4) {
			continue;
		}
		vec4 radius = textureLod(radii, at, level);
		float reach = min(radius.x / max(radius.z, 1e-7), own) / spacing;
		sum += behind * (a * a * covers(reach, tap.z) / spread_over(reach, rings));
	}
	return sum.a > 0.0 ? vec4(sum.rgb / sum.a, 1.0) : vec4(0.0);
}

void gather_near(vec2 uv, float own, float widest, out vec4 near, out vec4 fill) {
	int rings = clamp(int(ceil(widest)), 1, params.rings);
	float spacing = widest / float(rings);
	float level = level_of(spacing);
	measure_rings(rings);
	near = vec4(0.0);
	vec4 around = vec4(0.0);
	float open = 0.0;
	for (int i = 0; i < taps_of(rings); i++) {
		vec4 tap = kernel.taps[i];
		float a = aperture(tap);
		// In front of the focus the image of the aperture is upside down.
		vec2 at = uv - tap.xy * (a * tap.z * spacing) / params.half_size;
		// A pixel blurred less than the gap between taps reads itself sharper than that gap.
		float detail = i == 0 && own > 0.0 ? min(level, level_of(own)) : level;
		vec4 front = textureLod(near_layer, at, detail);
		if (front.a > 1e-4) {
			vec4 radius = textureLod(radii, at, detail);
			float reach = radius.y / max(radius.w, 1e-7) / spacing;
			near += front * (a * a * covers(reach, tap.z) / spread_over(reach, rings));
		}
		if (own > 0.0) {
			vec4 rest = textureLod(focus_layer, at, detail) + textureLod(far_layer, at, detail);
			float closeness = 1.0 / (1.0 + tap.z * tap.z);
			around += rest * (a * a * closeness);
			open += rest.a * a * a;
		}
	}
	if (near.a > 1.0) {
		near /= near.a;
	}
	fill = vec4(0.0);
	if (own > 0.0) {
		// Deep inside a near object nothing else is in reach, and whatever its opacity lacks is itself.
		vec3 itself = near.rgb / max(near.a, 1e-4);
		float known = clamp(4.0 * open / before[rings + 1], 0.0, 1.0);
		fill = vec4(mix(itself, around.rgb / max(around.a, 1e-4), around.a > 1e-4 ? known : 0.0), 1.0);
	}
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, ivec2(params.half_size)))) {
		return;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.half_size;
	vec2 across = (uv * 2.0 - 1.0) * vec2(params.half_size.x / params.half_size.y, 1.0);
	squeeze = across / length(vec2(params.half_size.x / params.half_size.y, 1.0)) * params.cat_eye * 0.5;
	vec4 radius = texelFetch(radii, cell, 0);
	float behind = texelFetch(far_layer, cell, 0).a;
	float front = texelFetch(near_layer, cell, 0).a;

	vec4 far = vec4(0.0);
	if (behind > 0.0) {
		far = gather_far(uv, max(radius.x / max(radius.z, 1e-7), SHARP));
	}
	vec4 near = vec4(0.0);
	vec4 fill = vec4(0.0);
	float widest = texelFetch(tiles, cell / params.tile, 0).x;
	if (widest > 0.0) {
		gather_near(uv, front > 0.0 ? max(radius.y / max(radius.w, 1e-7), SHARP) : 0.0, max(widest, SHARP), near, fill);
	}
	imageStore(far_blur, cell, far);
	imageStore(near_blur, cell, near);
	imageStore(near_fill, cell, fill);
}
