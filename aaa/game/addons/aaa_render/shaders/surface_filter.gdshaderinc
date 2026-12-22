// Analytic filtering for procedural surfaces. Texture maps have mipmaps; a grid, a hash or a noise worked out in the
// shader has none, and MSAA and FXAA cannot help it: detail finer than a pixel is one random sample of itself, a
// different one every frame the camera creeps. The cure is to ask how much surface one pixel covers and to give the
// average over that, which these functions do. Include this in a spatial shader's fragment code:
//
//     vec3 reach = pixel_reach3(world_pos);           // metres of surface under a pixel, per axis
//     float w = max(reach.x, max(reach.y, reach.z));  // and at most
//     noise = mix(0.5, noise, band_keep(w * noise_cells_per_metre));
//
// surface_filter scales the width averaged over: 1 is the whole pixel, a hair above 0 the bare samples (what a
// supersampled reference wants). 0 switches every filter off, back to the look before them (the A/B in tests/test_shimmer.py).

uniform float surface_filter_set : hint_range(0.0, 1.0) = 1.0;
// The quality setting (AaaQuality: 0 on LOW, 1 above), multiplied in so one switch turns every filter off.
global uniform float aaa_surface_filter;
#define surface_filter (surface_filter_set * aaa_surface_filter)

// How far a coordinate moves across one pixel, per axis (the root of both screen directions, so it does not jump
// as the view turns). Take it of something continuous (a position), never of a fract() or a floor().
vec2 pixel_reach2(vec2 p) {
	vec2 dx = dFdx(p);
	vec2 dy = dFdy(p);
	return sqrt(dx * dx + dy * dy) * surface_filter;
}

vec3 pixel_reach3(vec3 p) {
	vec3 dx = dFdx(p);
	vec3 dy = dFdy(p);
	return sqrt(dx * dx + dy * dy) * surface_filter;
}

// How much of a noise's own contrast is left when a pixel covers `cells` of its lattice cells: all below half a cell,
// none from one and a half (a cell is half a period, so one cell a pixel is the Nyquist limit).
float band_keep(float cells) {
	return 1.0 - smoothstep(0.5, 1.5, cells);
}

// Lines of width `duty` centred on every integer (duty 0..1 of the period), averaged over `reach` periods round x:
// how much of the pixel is line. Exact at any distance, so a far grid turns into its mean and not into moire.
float line_coverage(float x, float duty, float reach) {
	float w = max(reach, 1e-4);
	vec2 at = x + 0.5 + vec2(-0.5, 0.5) * w;
	vec2 area = floor(at) * duty + clamp(fract(at) - 0.5 + 0.5 * duty, 0.0, duty);
	return clamp((area.y - area.x) / w, 0.0, 1.0);
}

// For small loose pieces (a MultiMesh of unit-sized meshes, scaled per instance): what to scale VERTEX by, so that a
// piece shrinks to nothing between SMALL_PIECE_PIXELS.y and .x pixels across. Near a pixel in size it is hit by a sample
// in one frame and missed in the next, which reads as sparkling dust. Orthographic views (captures) keep every piece.
const vec2 SMALL_PIECE_PIXELS = vec2(1.0, 2.5);

float small_piece_scale(mat4 model, mat4 view, mat4 projection, vec2 viewport_size) {
	if (surface_filter <= 0.0 || projection[3][3] != 0.0) {
		return 1.0;
	}
	float across = max(length(model[0].xyz), max(length(model[1].xyz), length(model[2].xyz)));
	float away = max(-(view * model[3]).z, 0.01);
	float pixels = across * abs(projection[1][1]) * viewport_size.y * 0.5 / away;
	return mix(1.0, smoothstep(SMALL_PIECE_PIXELS.x, SMALL_PIECE_PIXELS.y, pixels), surface_filter);
}
