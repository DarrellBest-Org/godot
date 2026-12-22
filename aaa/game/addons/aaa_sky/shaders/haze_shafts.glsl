#[compute]
#version 450
// What the clouds' shadows change in the air on the whole way to the sky, finer than the haze's grid can hold it.
// Divided by the haze's phase, whose peak round the sun is narrower than a texel.

// air.glslinc 24f96049c831
#include "air.glslinc"
// air_map.glslinc d70b4d3aa913
#include "air_map.glslinc"
// shafts.glslinc fe437b16c0ab
#include "shafts.glslinc"

layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 0, binding = 1) uniform sampler2D transmittance;
layout(set = 0, binding = 3, rgba16f) uniform restrict writeonly image2D result;
layout(set = 0, binding = 5) uniform sampler2D cloud_shadow;
layout(set = 0, binding = 6) uniform sampler2D cloud_mean;
layout(push_constant, std430) uniform Push {
	vec4 corner; // view ray (world, unit length along the view axis) at the top left
	vec4 across; // to the top right; w is how strong shafts are
	vec4 down; // to the bottom left; w is the range in km
	vec4 eye; // height in km
	vec4 shade; // the cloud shadow map: centre (x, z) from the eye in km, and axis
}
push;

const int STEPS = 96;

void main() {
	ivec2 at = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = imageSize(result);
	if (any(greaterThanEqual(at, size))) {
		return;
	}
	vec2 unit = (vec2(at) + 0.5) / vec2(size);
	vec3 eye = normalize(push.corner.xyz + push.across.xyz * unit.x + push.down.xyz * unit.y);
	float height = max(push.eye.x, 0.001);
	float nu = dot(eye, p.sun.xyz);
	vec2 mean = textureLod(cloud_mean, vec2(0.5), 0.0).rg;
	// Above the clouds nothing is in their shadow.
	float top = max(p.clouds.x + p.clouds.y, p.mid.y > 0.0 ? p.mid.x : 0.0);
	float end = push.down.w;
	if (eye.y > 0.0 && height < top) {
		end = min(end, (top - height) / eye.y);
	}
	vec4 through = vec4(1.0);
	vec4 shafts = vec4(0.0);
	float from = 0.0;
	for (int i = 0; i < STEPS; i++) {
		float share = float(i + 1) / float(STEPS);
		float to = share * share * end;
		float t = 0.5 * (from + to);
		float here = max(height_at(height, eye.y, t), 0.0);
		vec3 density = density_at(here);
		vec4 loss = max(loss_at(density), vec4(1e-9));
		vec4 left = exp(-loss * (to - from));
		vec3 place = eye * t + vec3(0.0, push.eye.x, 0.0);
		shafts += through * lamp_source(transmittance, height, here, density, nu, t) *
				shaft_at(cloud_shadow, mean, push.shade, push.across.w, place) * (1.0 - left) / loss;
		through *= left;
		from = to;
	}
	imageStore(result, at, vec4(to_rgb(shafts * p.solar) / aerosol_phase(nu), 0.0));
}
