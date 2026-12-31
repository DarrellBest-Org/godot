#[versions]

single = "";
msaa = "#define MSAA";

#[compute]
#version 450
#VERSION_DEFINES
// Depth of field, pass 10: the half-resolution blur laid back into the full frame, by each pixel's own blur. A pixel in
// focus with nothing blurred in front of it is not written at all.

#include "dof.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D scene_color;
#ifdef MSAA
layout(set = 0, binding = 1) uniform sampler2DMS scene_depth;
#else
layout(set = 0, binding = 1) uniform sampler2D scene_depth;
#endif
layout(set = 0, binding = 2) uniform sampler2D lens;
layout(set = 0, binding = 3) uniform sampler2D far_blur;
layout(set = 0, binding = 4) uniform sampler2D near_blur;
layout(set = 0, binding = 5) uniform sampler2D near_fill;
layout(set = 0, binding = 6) uniform sampler2D focus_layer;

layout(push_constant, std430) uniform Params {
	vec4 unproject;
	vec2 size;
	vec2 half_size;
	float max_radius;
	int debug_view;
	vec2 pad;
} params;

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, ivec2(params.size)))) {
		return;
	}
	vec4 focus = texelFetch(lens, ivec2(0), 0);
#ifdef MSAA
	int samples = textureSamples(scene_depth);
#else
	const int samples = 1;
#endif
	vec2 blurred = vec2(0.0); // far, near
	float widest = 0.0;
	vec2 span = vec2(1e9, -1e9);
	for (int s = 0; s < samples; s++) {
		float r = blur_radius(inverse_distance(texelFetch(scene_depth, pixel, s).r, params.unproject), focus, params.max_radius);
		blurred += layers(r) / float(samples);
		widest = abs(r) > abs(widest) ? r : widest;
		span = vec2(min(span.x, r), max(span.y, r));
	}
	if (params.debug_view == 1) {
		float share = widest / params.max_radius;
		imageStore(scene_color, pixel, vec4(max(-share, 0.0), abs(widest) < 0.5 ? 0.5 : 0.0, max(share, 0.0), 1.0));
		return;
	}
	vec2 uv = (vec2(pixel) + 0.5) * 0.5 / params.half_size;
	vec4 near = textureLod(near_blur, uv, 0.0);
	if (blurred == vec2(0.0) && near.a <= 0.0) {
		return;
	}
	vec4 drawn = imageLoad(scene_color, pixel);
	vec3 far = drawn.rgb;
	vec3 behind = drawn.rgb;
	vec3 sharp = drawn.rgb;
	if (blurred.x > 0.0) {
		vec4 b = textureLod(far_blur, uv, 0.0);
		far = b.a > 0.0 ? b.rgb / b.a : far;
	}
	if (blurred.y > 0.0) {
		vec4 b = textureLod(near_fill, uv, 0.0);
		behind = b.a > 0.0 ? b.rgb / b.a : behind;
	}
	float in_focus = 1.0 - blurred.x - blurred.y;
#ifdef MSAA
	// A resolved edge pixel already holds some of the unblurred background. The object's own colour is read beside it.
	if (in_focus > 0.0 && span.y - span.x > 1.0) {
		vec4 beside = textureLod(focus_layer, uv, 0.0);
		if (beside.a > 1e-3) {
			sharp = beside.rgb / beside.a;
		}
	}
#endif
	vec3 color = sharp * in_focus + far * blurred.x + behind * blurred.y;
	color = near.rgb + color * (1.0 - near.a);
	imageStore(scene_color, pixel, vec4(color, drawn.a));
}
