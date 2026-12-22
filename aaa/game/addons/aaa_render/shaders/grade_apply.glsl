#[compute]
#version 450
// Film grade, pass 3: exposure by region, then the colourist's controls, on the HDR frame.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D scene_color;
layout(set = 0, binding = 1) uniform sampler2D grid;

layout(push_constant, std430) uniform Params {
	vec4 white[3]; // rows of the white balance; w: middle grey, tile pixels, contrast
	vec4 shadows; // rgb stops, a saturation
	vec4 midtones;
	vec4 highlights;
	vec4 local; // highlights and shadows held back (0 to 1), detail, share of the plain blur
	vec2 tiles; // 0: no local exposure
	vec2 pad;
} params;

#include "grade.glslinc"

vec2 slab_at(vec2 at, int slab) {
	// `at` in tiles, held half a tile inside the slab so the filter never reads the next one.
	vec2 held = clamp(at, vec2(0.5), params.tiles - 0.5);
	return textureLod(grid, vec2(held.x + float(slab) * params.tiles.x, held.y) / vec2(textureSize(grid, 0)), 0.0).xy;
}

void main() {
	ivec2 cell = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(cell, imageSize(scene_color)))) {
		return;
	}
	float middle_grey = params.white[0].w;
	vec4 drawn = imageLoad(scene_color, cell);
	vec3 color = min(mix(drawn.rgb, vec3(0.0), isnan(drawn.rgb)), vec3(60000.0));

	if (params.tiles.x > 0.0) {
		float stops = stops_of(color, middle_grey);
		vec2 at = (vec2(cell) + 0.5) / params.white[1].w;
		float slab = clamp(slab_of(stops), 0.0, float(BINS - 1));
		int low = min(int(slab), BINS - 2);
		vec2 near = mix(slab_at(at, low), slab_at(at, low + 1), slab - float(low));
		vec2 plain = slab_at(at, BINS);
		// How bright the surface round this pixel is. The grid alone flattens a region completely; a share of the plain
		// blur keeps some of the falloff the eye expects (as Unreal's local exposure does).
		float around = near.y > 1e-4 ? near.x / near.y : stops;
		around = mix(around, plain.x / max(plain.y, 1e-4), params.local.w);
		float held = around * (1.0 - (around > 0.0 ? params.local.x : params.local.y));
		color *= exp2(held + (stops - around) * params.local.z - stops);
	}

	color = max(vec3(dot(params.white[0].rgb, color), dot(params.white[1].rgb, color), dot(params.white[2].rgb, color)), vec3(0.0));

	float stops = stops_of(color, middle_grey);
	float dark = 1.0 - smoothstep(-5.0, 0.0, stops);
	float bright = smoothstep(0.0, 4.0, stops);
	vec4 zone = params.shadows * dark + params.highlights * bright + params.midtones * (1.0 - dark - bright);
	color = max(mix(vec3(dot(color, vec3(0.2126, 0.7152, 0.0722))), color, zone.a), vec3(0.0));
	color *= exp2(zone.rgb + stops * (params.white[2].w - 1.0));
	imageStore(scene_color, cell, vec4(color, drawn.a));
}
