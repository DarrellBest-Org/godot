#[compute]
#version 450
// Sun shafts, pass 1: what can cast a shaft. Open sky seen past the geometry (windows, roof holes) and
// pixels bright enough to be sunlit, faded with distance from the sun on screen. Half resolution.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict readonly image2D scene_color;
layout(set = 0, binding = 1) uniform sampler2D scene_depth;
layout(rgba16f, set = 0, binding = 2) uniform restrict writeonly image2D mask;

layout(push_constant, std430) uniform Params {
	vec2 sun_uv;
	vec2 mask_size;
	float luminance_threshold;
	float sky_cap;
	float falloff_radius;
	float aspect;
} params;

float luminance(vec3 c) {
	return dot(c, vec3(0.2126, 0.7152, 0.0722));
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (cell.x >= int(params.mask_size.x) || cell.y >= int(params.mask_size.y)) {
		return;
	}
	ivec2 full_size = imageSize(scene_color);
	vec3 sum = vec3(0.0);
	float sky = 0.0;
	for (int i = 0; i < 4; i++) {
		ivec2 p = min(cell * 2 + ivec2(i & 1, i >> 1), full_size - 1);
		vec3 c = imageLoad(scene_color, p).rgb;
		// Reversed Z: the far plane (open sky) is 0.
		bool open = texelFetch(scene_depth, p, 0).r <= 0.0;
		float lum = luminance(c);
		float weight = open ? min(lum, params.sky_cap) / max(lum, 1e-4) : max(lum - params.luminance_threshold, 0.0) / max(lum, 1e-4);
		sum += c * weight;
		sky += open ? 1.0 : 0.0;
	}
	vec2 uv = (vec2(cell) + 0.5) / params.mask_size;
	vec2 offset = (uv - params.sun_uv) * vec2(params.aspect, 1.0);
	float falloff = clamp(1.0 - length(offset) / params.falloff_radius, 0.0, 1.0);
	imageStore(mask, cell, vec4(sum * 0.25 * falloff * falloff, sky * 0.25));
}
