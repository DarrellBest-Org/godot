#[versions]

single = "";
msaa = "#define MSAA";
single_count = "#define COUNT_WORK";
msaa_count = "#define MSAA\n#define COUNT_WORK";

#[compute]
#version 450
#VERSION_DEFINES
// Contact shadows, pass 6, over the listed tiles: takes this light's share out of the frame where it is blocked. The renderer has already
// added all lights up, so the share is worked out: the light on the surface is energy * N.L from this light plus `fill`
// from everything else, and the surface's colour cancels out of the ratio. How much of the light the shadow map has
// already taken is read off the brightest like surface close by, so nothing is taken twice.

#include "contact_shadows.glslinc"
#include "contact_shadows_listed.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 1) uniform restrict image2D scene_color;
layout(set = 0, binding = 2) uniform sampler2D shadow;
layout(set = 0, binding = 3) uniform SCENE_SAMPLER scene_depth;
layout(set = 0, binding = 4) uniform SCENE_SAMPLER scene_normal;

layout(push_constant, std430) uniform Params {
	float blur; // in pixels
	float pad0;
	float pad1;
	float pad2;
} params;

const int AROUND = 2; // taps each way, two pixels apart: past a shadow map's blurred edge

// The mask at a pixel, from the 3 x 3 traced pixels round it that lie on its surface: the blur, and at half resolution
// what brings the mask back up, in one.
float mask_at(ivec2 pixel, float distance_here) {
	ivec2 cell = pixel / frame.stride;
	ivec2 last = (ivec2(frame.size) - 1) / frame.stride;
	vec2 taps[9];
	float most = 0.0;
	for (int i = 0; i < 9; i++) {
		taps[i] = texelFetch(shadow, clamp(cell + ivec2(i % 3, i / 3) - 1, ivec2(0), last), 0).rg;
		most = max(most, taps[i].r);
	}
	COUNT(WORK_APPLY_READS, 9);
	if (most <= 0.0) {
		return 0.0;
	}
	// The surface's slope from the flatter side, so a floor seen at a low angle still blurs.
	vec2 before = vec2(taps[4].g - taps[3].g, taps[4].g - taps[1].g);
	vec2 after = vec2(taps[5].g - taps[4].g, taps[7].g - taps[4].g);
	vec2 slope = mix(before, after, lessThan(abs(after), abs(before))) / float(frame.stride);
	float tolerance = max(distance_here * 0.002, max(abs(slope.x), abs(slope.y)) * 0.5);
	float total = 0.0;
	float weights = 0.0;
	for (int i = 0; i < 9; i++) {
		ivec2 there = cell + ivec2(i % 3, i / 3) - 1;
		if (taps[i].g <= 0.0 || any(lessThan(there, ivec2(0))) || any(greaterThan(there, last))) {
			continue;
		}
		vec2 from_here = vec2(there * frame.stride - pixel);
		float off = (taps[i].g - distance_here - dot(slope, from_here)) / tolerance;
		float weight = exp(-2.0 * dot(from_here, from_here) / (params.blur * params.blur)) * exp(-off * off);
		total += taps[i].r * weight;
		weights += weight;
	}
	return weights > 1e-4 ? total / weights : taps[4].r;
}

void main() {
	int tile;
	ivec2 pixel = listed_pixel(tile);
	if (pixel.x >= int(frame.size.x) || pixel.y >= int(frame.size.y)) {
		return;
	}
	float depth = 0.0;
	vec3 here = vec3(0.0);
	vec4 found = vec4(0.0);
	if (frame.stride == 1) {
		found = texelFetch(shadow, pixel, 0);
		COUNT(WORK_APPLY_READS, 1);
	} else {
		depth = texelFetch(scene_depth, pixel, 0).r;
		COUNT(WORK_APPLY_READS, 1);
		here = view_position(vec2(pixel), depth);
		found.g = depth > 0.0 ? -here.z : 0.0;
	}
	float blocked = found.r;
	if (params.blur > 0.0 && found.g > 0.0) {
		blocked = mask_at(pixel, found.g);
	}
	if (frame.debug > 0.5) {
		imageStore(scene_color, pixel, vec4(vec3(1.0 - blocked), 1.0));
		return;
	}
	// 1/255: below this the difference is not visible, and the pixel stays exactly as it was.
	if (!(blocked > 0.004)) {
		return;
	}
	if (frame.stride == 1) {
		depth = texelFetch(scene_depth, pixel, 0).r;
		COUNT(WORK_APPLY_READS, 1);
		here = view_position(vec2(pixel), depth);
	}
	vec3 normal = normalize(texelFetch(scene_normal, pixel, 0).xyz * 2.0 - 1.0);
	COUNT(WORK_APPLY_READS, 2);
	vec4 color = imageLoad(scene_color, pixel);
	vec4 to_light = towards_light(here);
	vec3 direct = frame.energy.rgb * max(dot(normal, to_light.xyz), 0.0) * falloff(to_light);
	vec3 fill = frame.fill.rgb;
	if (frame.stride != 1) {
		found.b = clamp(luminance(color.rgb) / max(luminance(direct + fill), 1e-6), 0.0, 1.0);
	}

	float whole = found.b;
	int apart = 2 / frame.stride;
	ivec2 last = (ivec2(frame.size) - 1) / frame.stride;
	for (int y = -AROUND; y <= AROUND; y++) {
		for (int x = -AROUND; x <= AROUND; x++) {
			ivec2 cell = clamp(pixel / frame.stride + ivec2(x, y) * apart, ivec2(0), last);
			vec4 beside = texelFetch(shadow, cell, 0);
			if (abs(beside.g - found.g) < found.g * 0.02) {
				whole = max(whole, beside.b);
			}
		}
	}
	COUNT(WORK_APPLY_READS, 25);
	COUNT(WORK_DARKENED, 1);
	// How much of this light the pixel still has.
	float sun = luminance(direct);
	float shade = luminance(fill);
	float has = clamp((found.b / max(whole, 1e-6) * (sun + shade) - shade) / max(sun, 1e-6), 0.0, 1.0);
	// All of it dark close by? Then there is nothing to compare with, but a surface in shade shows at most `fill` (a
	// white one): no brighter than that, it is taken to be in shade already.
	float lit = smoothstep(0.7 * shade, shade, whole * (sun + shade));
	float keeps = min(has, 1.0 - blocked * frame.fill.w * lit);
	vec3 kept = (fill + direct * keeps) / max(fill + direct * has, vec3(1e-6));
	imageStore(scene_color, pixel, vec4(color.rgb * kept, color.a));
}
