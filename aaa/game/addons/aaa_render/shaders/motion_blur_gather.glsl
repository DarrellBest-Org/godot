#[compute]
#version 450
// Motion blur, pass 5: what each pixel saw while the shutter was open, gathered along the longest smear that can reach
// it. A tap counts if it could have crossed the pixel: it is in front and travels far enough, or it is behind and the
// pixel's own surface travels far enough to uncover it. After Jimenez 2014 ("Next Generation Post Processing in Call of
// Duty: Advanced Warfare") and Guertin et al. 2014 ("A Fast and Stable Feature-Aware Motion Blur Filter").
//
// Where the pixel itself moves another way than the longest smear, its own blur is gathered along its own path first,
// and only what passes in front of it is laid over that.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D copy; // linear filter
layout(set = 0, binding = 1) uniform sampler2D smear;
layout(set = 0, binding = 2) uniform sampler2D neighbours;
layout(rgba16f, set = 0, binding = 3) uniform restrict writeonly image2D scene_color;

layout(push_constant, std430) uniform Params {
	vec2 size;
	int tile_pixels;
	int samples;
	float frame; // shifts the noise each frame where a temporal filter follows, 0 elsewhere
	int debug_view;
	float max_pixels;
	float pad;
} params;

const float STILL = 0.5; // pixels: a shorter smear would not show

// Interleaved gradient noise (Jimenez 2014).
float noise(vec2 at) {
	at += 5.588238 * params.frame;
	return fract(52.9829189 * fract(dot(at, vec2(0.06711056, 0.00583715))));
}

// x: how much b lies behind a, y: how much in front of it. They add to 1.
vec2 order(float a, float b) {
	float behind = clamp(0.5 + (b - a) / (0.02 + 0.04 * min(a, b)), 0.0, 1.0);
	return vec2(behind, 1.0 - behind);
}

struct Tap {
	vec3 color;
	float metres;
	float travel; // along the gather's direction, in pixels
};

Tap tap(vec2 at, vec2 direction) {
	Tap t;
	// Past the frame's edge nothing is known: the edge pixel stands in.
	vec2 held = clamp(at, vec2(0.5), params.size - 0.5);
	vec3 s = texelFetch(smear, ivec2(held), 0).xyz;
	t.color = textureLod(copy, held / params.size, 0.0).rgb;
	t.metres = s.z;
	t.travel = abs(dot(s.xy, direction));
	return t;
}

// 1 while a surface travelling `travel` pixels covers something `offset` away, falling to 0 over one tap's step.
float covers(float travel, float offset, float spacing) {
	return clamp((travel - offset) / spacing + 0.5, 0.0, 1.0);
}

// Colour (already weighted) and how much of the exposure it accounts for, along `path`. With `over_only`, just what
// passes in front of the pixel.
vec4 gather(vec2 centre, vec3 own, vec2 path, int pairs, float jitter, bool over_only) {
	float reach = length(path);
	vec2 direction = path / reach;
	float own_travel = abs(dot(own.xy, direction));
	float spacing = max(reach / float(pairs), 1.0);
	vec4 sum = vec4(0.0);
	for (int i = 0; i < pairs; i++) {
		float offset = (float(i) + jitter) / float(pairs) * reach;
		Tap a = tap(centre + direction * offset, direction);
		Tap b = tap(centre - direction * offset, direction);
		vec2 order_a = order(own.z, a.metres);
		vec2 order_b = order(own.z, b.metres);
		float over_a = order_a.y * covers(a.travel, offset, spacing);
		float over_b = order_b.y * covers(b.travel, offset, spacing);
		if (over_only) {
			sum += vec4(a.color, 1.0) * over_a + vec4(b.color, 1.0) * over_b;
			continue;
		}
		float own_covers = covers(own_travel, offset, spacing);
		float weight_a = over_a + order_a.x * own_covers;
		float weight_b = over_b + order_b.x * own_covers;
		// What a moving surface hides is unknown on its own side: the tap on the other side stands in.
		bool farther = a.metres > b.metres;
		bool faster = b.travel > a.travel;
		float mirrored_a = farther && faster ? weight_b : weight_a;
		float mirrored_b = farther || faster ? weight_b : weight_a;
		sum += vec4(a.color, 1.0) * mirrored_a + vec4(b.color, 1.0) * mirrored_b;
	}
	return sum / float(pairs * 2);
}

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (pixel.x >= int(params.size.x) || pixel.y >= int(params.size.y)) {
		return;
	}
	vec3 own = texelFetch(smear, pixel, 0).xyz;
	vec2 longest = texelFetch(neighbours, pixel / params.tile_pixels, 0).xy;
	if (params.debug_view == 1) {
		imageStore(scene_color, pixel, vec4(abs(own.xy), length(longest), params.max_pixels) / params.max_pixels);
		return;
	}
	if (length(longest) < STILL) {
		return; // nothing near moves: the frame stands as drawn
	}
	vec2 centre = vec2(pixel) + 0.5;
	vec4 drawn = texelFetch(copy, pixel, 0);
	float jitter = noise(vec2(pixel));
	int pairs = max(params.samples / 2, 1);
	float own_reach = length(own.xy);
	bool same_way = own_reach < STILL || min(length(own.xy - longest), length(own.xy + longest)) < 0.1 * length(longest) + STILL;
	vec3 result;
	if (same_way) {
		vec4 seen = gather(centre, own, longest, pairs, jitter, false);
		result = seen.rgb + drawn.rgb * (1.0 - seen.a);
	} else {
		int own_pairs = max(pairs / 2, 1);
		vec4 seen = gather(centre, own, own.xy, own_pairs, jitter, false);
		vec3 under = seen.rgb + drawn.rgb * (1.0 - seen.a);
		vec4 over = gather(centre, own, longest, max(pairs - own_pairs, 1), jitter, true);
		result = over.rgb + under * (1.0 - over.a);
	}
	imageStore(scene_color, pixel, vec4(result, drawn.a));
}
