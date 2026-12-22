#[versions]

single = "";
msaa = "#define MSAA";

#[compute]
#version 450
#VERSION_DEFINES
// Depth of field, pass 2: the frame at half resolution, split into what is behind the focus, in front of it and in it.
// Each layer is premultiplied by its coverage, so later filtering never mixes a sharp object into a blurred one.

#include "dof.glslinc"

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D scene_color;
#ifdef MSAA
layout(set = 0, binding = 1) uniform sampler2DMS scene_depth;
#else
layout(set = 0, binding = 1) uniform sampler2D scene_depth;
#endif
layout(set = 0, binding = 2) uniform sampler2D lens;
layout(rgba16f, set = 0, binding = 3) uniform restrict writeonly image2D far_layer;
layout(rgba16f, set = 0, binding = 4) uniform restrict writeonly image2D near_layer;
layout(rgba16f, set = 0, binding = 5) uniform restrict writeonly image2D focus_layer;
// Blur radius in half-resolution pixels times a weight (x far, y near), and those weights (z, w)
layout(rgba16f, set = 0, binding = 6) uniform restrict writeonly image2D radii;

layout(push_constant, std430) uniform Params {
	vec4 unproject;
	vec2 size;
	vec2 half_size;
	float max_radius; // full-resolution pixels
	float highlight_clamp;
	vec2 pad;
} params;

#ifdef MSAA
// Radius of the brightest pixel round this one, or 0 if none is brighter. Most of the light of a resolved edge pixel is
// the brighter surface's, so it must spread as that surface does (a lamp's rim as the lamp, not as the wall behind).
float brighter_neighbour(ivec2 pixel, float light, vec4 focus) {
	float found = 0.0;
	for (int i = 0; i < 9; i++) {
		ivec2 at = clamp(pixel + ivec2(i % 3, i / 3) - 1, ivec2(0), ivec2(params.size) - 1);
		float other = dot(texelFetch(scene_color, at, 0).rgb, vec3(0.2126, 0.7152, 0.0722));
		if (other > light) {
			light = other;
			found = blur_radius(inverse_distance(texelFetch(scene_depth, at, 0).r, params.unproject), focus, params.max_radius);
		}
	}
	return found;
}
#endif

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, ivec2(params.half_size)))) {
		return;
	}
	vec4 focus = texelFetch(lens, ivec2(0), 0);
	vec3 color[3] = vec3[3](vec3(0.0), vec3(0.0), vec3(0.0)); // far, near, in focus
	vec3 weight = vec3(0.0);
	vec3 coverage = vec3(0.0);
	vec4 radius = vec4(0.0);
	for (int i = 0; i < 4; i++) {
		ivec2 pixel = min(cell * 2 + ivec2(i & 1, i >> 1), ivec2(params.size) - 1);
		vec3 c = texelFetch(scene_color, pixel, 0).rgb;
		// One broken pixel must not become a broken disc.
		c = mix(clamp(c, vec3(0.0), vec3(60000.0)), vec3(0.0), isnan(c));
		float brightest = max(c.r, max(c.g, c.b));
		c *= min(1.0, params.highlight_clamp / max(brightest, 1e-6));
#ifdef MSAA
		int samples = textureSamples(scene_depth);
#else
		const int samples = 1;
#endif
		// Where radii are averaged, here and when shrinking, they count by their light: a lamp before a farther wall
		// must spread by the lamp's radius, whatever share of the texel the wall has.
		float light = (min(dot(c, vec3(0.2126, 0.7152, 0.0722)), 1000.0) + 0.01) * 0.01;
		vec3 part = vec3(0.0);
		vec2 reach = vec2(0.0);
		vec2 span = vec2(1e9, -1e9);
		for (int s = 0; s < samples; s++) {
			float r = blur_radius(inverse_distance(texelFetch(scene_depth, pixel, s).r, params.unproject), focus, params.max_radius);
			vec2 l = layers(r);
			span = vec2(min(span.x, r), max(span.y, r));
			part += vec3(l, 1.0 - l.x - l.y);
			reach += l * abs(r);
		}
		part /= float(samples);
		reach /= float(samples);
#ifdef MSAA
		if (span.y - span.x > 1.0) {
			float r = brighter_neighbour(pixel, dot(c, vec3(0.2126, 0.7152, 0.0722)), focus);
			vec2 l = layers(r);
			reach = vec2(l.x > 0.0 ? part.x * r : reach.x, l.y > 0.0 ? part.y * -r : reach.y);
		}
#endif
		radius += vec4(reach * 0.5, part.xy) * light;
		coverage += part;
		// An edge pixel resolved from surfaces in two layers has neither's colour: take the layer's colour from clean pixels
		// where there are any.
		vec3 w = part * (span.y - span.x > 1.0 && max(part.x, max(part.y, part.z)) < 0.999 ? 1e-3 : 1.0);
		color[0] += c * w.x;
		color[1] += c * w.y;
		color[2] += c * w.z;
		weight += w;
	}
	coverage *= 0.25;
	vec3 scale = coverage / max(weight, vec3(1e-9));
	imageStore(far_layer, cell, vec4(color[0] * scale.x, coverage.x));
	imageStore(near_layer, cell, vec4(color[1] * scale.y, coverage.y));
	imageStore(focus_layer, cell, vec4(color[2] * scale.z, coverage.z));
	imageStore(radii, cell, radius * 0.25);
}
