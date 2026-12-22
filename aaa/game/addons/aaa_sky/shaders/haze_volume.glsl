#[compute]
#version 450
// The air between the camera and everything in view, on a coarse grid through the frustum: light added (layer 0 of
// the pair) and share of the light behind that is left. Slice k is at (k / last)^2 of the range.

// air.glslinc 24f96049c831
#include "air.glslinc"
// air_map.glslinc d70b4d3aa913
#include "air_map.glslinc"
// shafts.glslinc fe437b16c0ab
#include "shafts.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D transmittance;
layout(set = 0, binding = 2) uniform sampler2D multiple;
layout(set = 0, binding = 3, rgba16f) uniform restrict image3D added;
layout(set = 0, binding = 4, rgba16f) uniform restrict writeonly image3D kept;
layout(push_constant, std430) uniform Push {
	vec4 corner; // view ray (world, unit length along the view axis) at the top left
	vec4 across; // to the top right; w is how strong shafts are
	vec4 down; // to the bottom left; w is the range in km
	vec4 eye; // height in km, 1 to add a second lamp to what the first left, km per unit, 1 when clouds shade this lamp
	vec4 shade; // the cloud shadow map: centre (x, z) from the eye in km, and axis
}
push;
layout(set = 0, binding = 5) uniform sampler2D cloud_shadow; // through all clouds, through the high ones alone
layout(set = 0, binding = 6) uniform sampler2D cloud_mean; // of that map

// Four places in a slice of a cell, at eighths and thirds of it: a fixed pattern, since the map is finer than the grid.
const vec3 PLACES[4] = vec3[](vec3(-0.125, -0.375, 0.125), vec3(0.375, -0.125, 0.375), vec3(-0.375, 0.125, 0.625),
		vec3(0.125, 0.375, 0.875));

float shaft(vec3 eye, vec3 right, vec3 below, float from, float to) {
	float sum = 0.0;
	vec2 mean = textureLod(cloud_mean, vec2(0.5), 0.0).rg;
	for (int i = 0; i < 4; i++) {
		vec3 at = (eye + right * PLACES[i].x + below * PLACES[i].y) * mix(from, to, PLACES[i].z);
		sum += shaft_at(cloud_shadow, mean, push.shade, push.across.w, at + vec3(0.0, push.eye.x, 0.0));
	}
	return 0.25 * sum;
}

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec3 size = imageSize(added);
	if (any(greaterThanEqual(at, size.xy))) {
		return;
	}
	vec2 unit = vec2(at) / vec2(size.xy - 1);
	vec3 eye = push.corner.xyz + push.across.xyz * unit.x + push.down.xyz * unit.y;
	float stretch = 1.0 / length(eye);
	eye *= stretch;
	vec3 right = push.across.xyz * stretch / float(size.x - 1);
	vec3 below = push.down.xyz * stretch / float(size.y - 1);
	float height = max(push.eye.x, 0.001);
	float nu = dot(eye, p.sun.xyz);
	city_ahead = toward_city(eye);
	vec4 light = vec4(0.0);
	vec4 through = vec4(1.0);
	vec4 shafts = vec4(0.0);
	float from = 0.0;
	for (int k = 0; k < size.z; k++) {
		float share = float(k) / float(size.z - 1);
		float to = share * share * push.down.w;
		if (k > 0) {
			if (push.eye.w > 0.0) {
				float t = 0.5 * (from + to);
				float here = max(height_at(height, eye.y, t), 0.0);
				vec3 density = density_at(here);
				vec4 loss = max(loss_at(density), vec4(1e-9));
				vec4 source = lamp_source(transmittance, height, here, density, nu, t) * shaft(eye, right, below, from, to);
				shafts += through * source * (1.0 - exp(-loss * (to - from))) / loss;
			}
			march_air(transmittance, multiple, height, eye.y, nu, from, to, 2, true, light, through);
		}
		vec3 before = push.eye.y > 0.0 ? imageLoad(added, ivec3(at, k)).rgb : vec3(0.0);
		// Their fourth numbers are for haze_material.gdshaderinc: the range, and the size of a unit.
		imageStore(added, ivec3(at, k), vec4(before + max(to_rgb((light + shafts) * p.solar), vec3(0.0)), push.down.w));
		// What is left of the light behind is the same for every lamp.
		if (push.eye.y == 0.0) {
			imageStore(kept, ivec3(at, k), vec4(share_to_rgb(through), push.eye.z));
		}
		from = to;
	}
}
