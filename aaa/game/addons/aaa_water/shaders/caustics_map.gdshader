// Draws the caustic map: a grid of light-beam cross-sections, each vertex moved to where its refracted sun ray lands at
// one depth. A beam's brightness is its area on the surface over its area where it lands (the Jacobian of the light
// map), and overlapping sheets add up, so folds come out right and light is neither made nor lost.
shader_type canvas_item;
render_mode unshaded, blend_add;

#include "water_common.gdshaderinc"

uniform vec2 field_size;       // metres covered by one layer (the water plus a margin)
uniform float texels_per_metre;
uniform float grid_step;       // metres between vertices: shorter waves are left out here and blur the result instead
uniform float layer_depth;     // metres below the surface
uniform vec3 sun_travel;       // the direction sunlight travels, in the water's frame

varying vec2 entered;
varying vec2 landed;

void vertex() {
	vec2 p = VERTEX / texels_per_metre - 0.5 * field_size;
	float lost;
	vec2 slope = water_slope(p, vec2(grid_step, 0.0), vec2(0.0, grid_step), lost);
	vec3 bent = refract(sun_travel, normalize(vec3(-slope.x, 1.0, -slope.y)), 1.0 / WATER_IOR);
	vec3 flat_bent = refract(sun_travel, vec3(0.0, 1.0, 0.0), 1.0 / WATER_IOR);
	// Relative to where the ray would land under still water, so each layer lines up with the surface above.
	vec2 land = p + layer_depth * (bent.xz / -bent.y - flat_bent.xz / -flat_bent.y);
	entered = p;
	landed = land / field_size + 0.5;
	VERTEX = (land + 0.5 * field_size) * texels_per_metre;
}

void fragment() {
	if (any(lessThan(landed, vec2(0.0))) || any(greaterThan(landed, vec2(1.0)))) {
		discard;
	}
	vec2 a = dFdx(entered);
	vec2 b = dFdy(entered);
	float gain = abs(a.x * b.y - a.y * b.x) * texels_per_metre * texels_per_metre;
	COLOR = vec4(vec3(min(gain, 60.0)), 1.0);
}
