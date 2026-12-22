#[versions]

single = "";
msaa = "#define MSAA";

#[compute]
#version 450
#VERSION_DEFINES
// Contact shadows, pass 3: takes this light's share out of the frame where it is blocked. The renderer has already
// added all lights up, so the share is worked out: the light on the surface is energy * N.L from this light plus `fill`
// from everything else, and the surface's colour cancels out of the ratio. How much of the light the shadow map has
// already taken is read off the brightest like surface close by, so nothing is taken twice.

#include "contact_shadows.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 1) uniform restrict image2D scene_color;
layout(set = 0, binding = 2) uniform sampler2D shadow;
layout(set = 0, binding = 3) uniform SCENE_SAMPLER scene_depth;
layout(set = 0, binding = 4) uniform SCENE_SAMPLER scene_normal;

const int AROUND = 2; // taps each way, two pixels apart: past a shadow map's blurred edge

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (pixel.x >= int(frame.size.x) || pixel.y >= int(frame.size.y)) {
		return;
	}
	vec4 found = texelFetch(shadow, pixel, 0);
	float blocked = found.r;
	if (frame.debug > 0.5) {
		imageStore(scene_color, pixel, vec4(vec3(1.0 - blocked), 1.0));
		return;
	}
	// 1/255: below this the difference is not visible, and the pixel stays exactly as it was.
	if (!(blocked > 0.004)) {
		return;
	}
	vec3 here = view_position(vec2(pixel), texelFetch(scene_depth, pixel, 0).r);
	vec3 normal = normalize(texelFetch(scene_normal, pixel, 0).xyz * 2.0 - 1.0);
	vec4 to_light = towards_light(here);
	vec3 direct = frame.energy.rgb * max(dot(normal, to_light.xyz), 0.0) * falloff(to_light);
	vec3 fill = frame.fill.rgb;

	float whole = found.b;
	ivec2 last = ivec2(frame.size) - 1;
	for (int y = -AROUND; y <= AROUND; y++) {
		for (int x = -AROUND; x <= AROUND; x++) {
			vec4 beside = texelFetch(shadow, clamp(pixel + ivec2(x, y) * 2, ivec2(0), last), 0);
			if (abs(beside.g - found.g) < found.g * 0.02) {
				whole = max(whole, beside.b);
			}
		}
	}
	// How much of this light the pixel still has.
	float sun = luminance(direct);
	float shade = luminance(fill);
	float has = clamp((found.b / max(whole, 1e-6) * (sun + shade) - shade) / max(sun, 1e-6), 0.0, 1.0);
	// All of it dark close by? Then there is nothing to compare with, but a surface in shade shows at most `fill` (a
	// white one): no brighter than that, it is taken to be in shade already.
	float lit = smoothstep(0.7 * shade, shade, whole * (sun + shade));
	float keeps = min(has, 1.0 - blocked * frame.fill.w * lit);
	vec3 kept = (fill + direct * keeps) / max(fill + direct * has, vec3(1e-6));
	vec4 color = imageLoad(scene_color, pixel);
	imageStore(scene_color, pixel, vec4(color.rgb * kept, color.a));
}
